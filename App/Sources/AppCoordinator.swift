import AppKit
import InstalloryCore
import Foundation
import UniformTypeIdentifiers

/// The result of a cleanup-script generation, carrying both the script and
/// the snapshot outcome. The sheet uses these flags to decide what status to show:
///  - `snapshotTaken == true`: snapshot was captured successfully.
///  - `snapshotFailed == true`: snapshot was requested but could not be saved.
///  - Both false: user chose to skip the snapshot (Never preference or explicit skip).
struct CleanupResult: Identifiable {
    let id = UUID()
    let script: GeneratedScript
    let restoreScript: GeneratedReinstallScript
    let snapshotTaken: Bool
    let snapshotFailed: Bool
}

typealias SnapshotCaptureOperation = @Sendable (
    _ packages: [Package],
    _ reason: SnapshotReason,
    _ note: String?
) async throws -> Snapshot

typealias SnapshotListOperation = @Sendable () async throws -> [SnapshotSummary]

/// Builds the scanners for one scan from the folders it may read.
typealias ScannerFactory = @MainActor (_ grantedURLs: [URL]) -> [any PackageScanner]

private struct PersistenceResources: Sendable {
    let database: Database
    /// Where the previous cache file went when it was too damaged to open.
    let damagedCopyName: String?
    let packageDAO: PackageDAO
    let scanRunDAO: ScanRunDAO
    let snapshotManager: SnapshotManager
    let provenanceDAO: ProvenanceDAO
    let packageUserStateDAO: PackageUserStateDAO
}

private enum PersistenceInitializationResult: Sendable {
    case ready(PersistenceResources)
    case failed(String)
}

/// Canonical UserDefaults key names. The original product was named "Backshelf";
/// keys carry an `app.installory.` prefix today and a one-time migration in
/// `init` copies any pre-existing `backshelf.` keys forward so settings survive
/// the rename without orphaning anyone.
private enum DefaultsKey {
    static let onboardingCompleted   = "app.installory.onboarding.completed"
    static let sortOrder             = "app.installory.ui.sortOrder"
    static let inventoryViewMode     = "app.installory.ui.inventoryViewMode"
    static let tableSortOrder        = "app.installory.ui.tableSortOrder"
    static let sidebarSelection      = "app.installory.ui.sidebarSelection"
    static let snapshotBeforeRemoval = "app.installory.settings.snapshotBeforeRemoval"
    static let removalStrategy       = "app.installory.settings.removalStrategy"
    static let scanOnLaunch          = "app.installory.settings.scanOnLaunch"
    static let firstScanTaken        = "app.installory.firstScanSnapshotTaken"
    static let migrationCompleted    = "app.installory.migration.fromBackshelf"
    static let provenanceCollection  = "app.installory.settings.provenanceCollection"
    static let launchDays            = "app.installory.review.launchDays"
    static let lastReviewPromptVersion = "app.installory.review.lastPromptedVersion"
}

@Observable
@MainActor
final class AppCoordinator {
    // MARK: - Scan state

    private(set) var packages: [Package] = [] {
        didSet { inventoryDerivedCache.invalidateInventory() }
    }
    private(set) var scanStatuses: [PackageManager: ScannerStatus] = [:]
    private(set) var isScanning = false
    private(set) var lastScanCompletedAt: Date?

    /// Counts how often sample data was loaded or left. Work that waits for
    /// something (a scan, a database read) remembers the value it started with
    /// and publishes nothing when it has changed, so real results never appear
    /// under the sample data banner and sample rows are never saved.
    @ObservationIgnored private var sessionGeneration = 0
    /// Set when a folder is allowed or removed during a scan. The running scan
    /// can't see that change, so it goes round once more before it ends.
    @ObservationIgnored private var rescanRequested = false
    /// Set when sample data interrupted a scan, or a folder was allowed while
    /// sample data was showing. Leaving sample data then always scans.
    @ObservationIgnored private var scanAfterDemo = false
    /// Replaces the real scanners in tests.
    @ObservationIgnored private let scannerFactory: ScannerFactory?

    /// True while install history (provenance) is being collected after a
    /// scan. Scan results are already visible; this only drives a small
    /// "Updating install history…" status. At most one collection runs: a new
    /// scan, a single-manager rescan or Clear History cancels it and waits.
    private(set) var isCollectingInstallHistory = false
    /// When install history was last read in this launch.
    private(set) var installHistoryReadAt: Date?
    @ObservationIgnored private var installHistoryTask: Task<Void, Never>?
    @ObservationIgnored private var installHistoryGeneration = 0
    /// File-cache writes of the running collection. Closed synchronously when
    /// install history is turned off, access is revoked, demo mode starts or
    /// history is cleared, so a cancelled run never writes afterwards.
    @ObservationIgnored private var installHistoryCacheGate: GatedProvenanceFileCacheStore?

    /// Non-nil when local persistence is unavailable — the SQLite cache couldn't
    /// be opened, or a save failed. The UI surfaces this so results that silently
    /// won't be remembered between launches don't look like a mysterious bug.
    private(set) var storageWarning: String?

    /// Managers whose scan is currently in flight, used for per-manager progress
    /// in the scanning empty state.
    private(set) var inFlightManagers: Set<PackageManager> = []

    // MARK: - UI state

    var searchQuery: String = ""
    var sidebarSelection: SidebarSelection? = .dashboard
    var sortOrder: PackageSortOrder = .recentlyInstalled
    var inventoryViewMode: InventoryViewMode = .list
    var tableSortOrder: [PackageTableSortDescriptor] = PackageTableSortDescriptor.defaultOrder
    var selectedPackage: Package? {
        didSet {
            if selectedPackage != nil { closingNote = nil }
        }
    }

    /// Incremented by ⌘F; searchable views observe it to focus their field.
    private(set) var searchFocusRequest = 0

    /// True when the current destination shows a search field.
    var canFocusSearch: Bool {
        sidebarSelection?.hasSearchField ?? false
    }

    /// Focuses the visible search field (Edit ▸ Find Packages, ⌘F).
    func focusSearch() {
        guard canFocusSearch else { return }
        if #available(macOS 15.0, *) {
            searchFocusRequest &+= 1
        } else {
            SearchFieldFocuser.focusSearchField(in: NSApp.keyWindow ?? NSApp.mainWindow)
        }
    }

    /// A user-initiated action failed. Presented as an alert and cleared on dismiss.
    ///
    /// Distinct from `storageWarning`, which is an ambient banner about the local cache:
    /// this reports that the thing the user just asked for did not happen.
    private(set) var actionError: String?

    func dismissActionError() {
        actionError = nil
    }

    // MARK: - Snapshot state

    /// Snapshot history is metadata-only. Exactly one full payload is retained
    /// after the user selects it.
    private(set) var snapshots: [SnapshotSummary] = []
    private(set) var loadedSnapshot: Snapshot?
    private var snapshotManager: SnapshotManager?
    private var snapshotCapture: SnapshotCaptureOperation?
    private var snapshotList: SnapshotListOperation?
    private var snapshotLoadRequestID: UUID?
    /// Demo snapshots cannot use persistence, so keep their encoded form and
    /// decode only the selected payload, matching production memory behavior.
    private var demoSnapshotDataByID: [UUID: Data] = [:]

    // MARK: - Baseline state

    /// An imported snapshot payload captured elsewhere (typically another Mac)
    /// that the live inventory is compared against.
    private(set) var baselinePayload: SnapshotPayload?

    /// The change set between the imported baseline and the live inventory.
    var baselineChangeSet: SnapshotChangeSet? {
        guard let baselinePayload else { return nil }
        return Baseline.changes(from: baselinePayload, to: packages)
    }

    // MARK: - Cleanup state

    var selectedForCleanup: Set<String> = [] {
        didSet {
            // Unticking a row makes it the user's own choice if it is ticked again.
            if !preselectedAsSafe.isSubset(of: selectedForCleanup) {
                preselectedAsSafe.formIntersection(selectedForCleanup)
            }
        }
    }
    var isCleanupMode: Bool = false {
        didSet {
            if !isCleanupMode { cleanupSelectionNotice = nil }
        }
    }
    /// Rows Installory ticked itself because they were safe to remove. They are
    /// unticked again when a later scan finds that something needs them.
    @ObservationIgnored private var preselectedAsSafe: Set<String> = []
    /// Says which of those rows were unticked, for the cleanup footer.
    private(set) var cleanupSelectionNotice: String?
    var cleanupResult: CleanupResult? = nil

    // MARK: - Onboarding

    var onboardingCompleted: Bool = UserDefaults.standard.bool(forKey: DefaultsKey.onboardingCompleted)

    // MARK: - Rating prompt

    /// Incremented when a rating request should be shown. RootView observes it
    /// and calls SwiftUI's `requestReview`; the coordinator stays UI-free.
    private(set) var reviewRequestToken = 0

    // MARK: - Clipboard notice

    /// Short confirmation shown after a menu command copies text (for example
    /// "Copied setup for Claude Code"). Cleared automatically.
    private(set) var clipboardNotice: String?
    @ObservationIgnored private var clipboardNoticeTask: Task<Void, Never>?

    // MARK: - Demo mode

    /// When true, the app is showing pre-populated sample data instead of a real
    /// scan. Demo mode is fully self-contained: it never reads the filesystem,
    /// writes to the database, or makes network calls. It exists so the app's
    /// full feature set can be verified on a machine with no package managers
    /// installed (for example, App Review's clean test device).
    private(set) var isDemoMode: Bool = false

    /// True when the process was launched in demo mode via `-demo` argument or
    /// the `INSTALLORY_DEMO=1` environment variable. Lets App Review script the
    /// demo without any clicks.
    private static var demoLaunchRequested: Bool {
        CommandLine.arguments.contains("-demo")
            || ProcessInfo.processInfo.environment["INSTALLORY_DEMO"] == "1"
    }

    // MARK: - Settings

    var snapshotBeforeRemoval: SnapshotPreference = .ask
    /// Which removal the generated scripts use. Changing it re-scopes the
    /// cleanup selection, because some rows (real skill folders) only have a
    /// runnable command when moving to the Trash.
    var removalStrategy: RemovalStrategy = .uninstall {
        didSet {
            guard oldValue != removalStrategy else { return }
            reconcileCleanupSelectionForCurrentSidebar()
        }
    }
    var scanOnLaunch: Bool = true

    /// When true, Installory reads shell history and Claude Code session logs
    /// during scans to build install-origin evidence per package.
    ///
    /// Defaults to `false`. The collectors must never be called until the user
    /// explicitly opts in via Settings → Privacy → Provenance.
    var provenanceCollection: Bool = false {
        didSet {
            if !provenanceCollection { stopInstallHistoryCollection() }
            // A running scan starts the collection itself when it ends.
            guard provenanceCollection, !oldValue,
                  hasHydratedPersistedState, !isScanning,
                  !packages.isEmpty, provenanceAccessGranted
            else { return }
            startInstallHistoryCollection()
        }
    }

    // MARK: - Removal flow (coordinator-driven "Ask" dialog)

    /// Non-nil when the user triggered a per-package removal and the snapshot
    /// preference is `.ask`. RootView presents the snapshot-choice sheet while
    /// this is set; the sheet clears it on confirm or cancel.
    var pendingRemovalPackages: [Package]? = nil

    /// True while a confirmed removal is generating its script (and capturing a
    /// snapshot if asked). The snapshot-choice buttons are disabled meanwhile.
    private(set) var isPreparingRemovalScript = false

    /// One sheet hosts the whole removal flow: the snapshot question and then
    /// the generated script. RootView switches the content in place instead of
    /// dismissing one sheet and presenting another, because presenting a
    /// second `.sheet` in the same update that dismisses the first is dropped
    /// by SwiftUI on macOS. That is how "Skip Snapshot" produced no script.
    var isRemovalSheetPresented: Bool {
        cleanupResult != nil || pendingRemovalPackages != nil
    }

    /// Called when the removal sheet is dismissed (Done, Cancel, Escape).
    func dismissRemovalSheet() {
        guard !isPreparingRemovalScript else { return }
        cleanupResult = nil
        pendingRemovalPackages = nil
    }

    // MARK: - Description corpus

    private(set) var descriptionStore: DescriptionStore = DescriptionStore()

    // MARK: - Infrastructure

    let folderAccess = FolderAccessManager()
    @ObservationIgnored private let inventoryDerivedCache = InventoryDerivedCache()
    private(set) var database: Database?
    private var packageDAO: PackageDAO?
    private var scanRunDAO: ScanRunDAO?
    private var provenancePersistence: ProvenancePersistenceClient?
    private var packageUserStatePersistence: PackageUserStatePersistenceClient?
    private var dataDirectory: URL?
    @ObservationIgnored private var persistenceInitializationTask: Task<
        PersistenceInitializationResult,
        Never
    >?
    private var hasHydratedPersistedState = false
    private var isHydratingPersistedState = false
    @ObservationIgnored private var hydrationWaiters: [CheckedContinuation<Void, Never>] = []

    /// Provenance evidence keyed by package ID. Populated after opted-in scans;
    /// demo mode supplies its own bundled sample evidence.
    private(set) var provenanceByPackageId: [String: ProvenanceEvidence] = [:] {
        didSet { inventoryDerivedCache.invalidateProvenance() }
    }

    /// Per-package user annotations (hidden, pinned, note) keyed by package ID.
    private(set) var packageUserStates: [String: PackageUserState] = [:]
    /// True once the saved annotations were read. Every save writes a whole row
    /// from memory, so saving before that would erase what is stored.
    @ObservationIgnored private var userStatesLoaded = false
    /// The latest annotation save. Each save waits for the one before it.
    @ObservationIgnored private var userStateWriteTask: Task<Void, Never>?
    /// The saved inventory couldn't be read at launch; the next scan retries.
    @ObservationIgnored private var inventoryLoadFailed = false

    /// The detail view hands in its note draft just after it closes. When
    /// sample data is loaded or left, that is after the annotations were
    /// swapped, so remember which side the draft belongs to.
    private struct ClosingNote {
        let packageID: String
        let state: PackageUserState?
        let canSave: Bool
    }
    @ObservationIgnored private var closingNote: ClosingNote?

    /// Development projects discovered under the user's granted project
    /// directories. In-memory only — recomputed on each scan, never persisted.
    private(set) var projectWorkspaces: [ProjectWorkspace] = []

    /// The latest AI setup audit (MCP servers, instruction files, agent
    /// permissions). In-memory only; recomputed on each scan when the home
    /// folder is granted. Values in it were masked at parse time.
    private(set) var agentConfigAudit: AgentConfigAudit? {
        didSet {
            let programs = ProgramsInUse(audit: agentConfigAudit)
            // Keeping an equal value keeps comparing it with the cached one cheap.
            if programs != auditedProgramsInUse { auditedProgramsInUse = programs }
        }
    }
    /// Built once per audit, not once per package. Read through `programsInUse`.
    @ObservationIgnored private var auditedProgramsInUse = ProgramsInUse.none
    /// When `agentConfigAudit` was produced.
    private(set) var agentConfigAuditedAt: Date?

    /// Minimum interval between automatic scans triggered by `autoScanIfNeeded`.
    /// Manual `refresh()` ignores this — the user pressing ⌘R always rescans.
    private static let autoScanCooldown: TimeInterval = 60

    // MARK: - Computed: provenance access

    /// True when a security-scoped bookmark covering the user's home directory
    /// exists in `FolderAccessManager`, indicating the user has granted read
    /// access for provenance collection.
    var provenanceAccessGranted: Bool {
        let homePath = UserHome.directory.path
        return folderAccess.grantedPath(covering: homePath) != nil
    }

    /// Install history is switched on but cannot run: no grant covers the real
    /// home folder. Before 1.6 the check used the sandbox container's home, so
    /// upgraders can have the toggle on without a usable grant. Shown honestly
    /// rather than flipping the stored toggle.
    var installHistoryNeedsHomeAccess: Bool {
        !isDemoMode && provenanceCollection && !provenanceAccessGranted
    }

    /// The saved results are still being opened, so an empty list says nothing
    /// yet. Takes longest on the first launch after an update.
    var isOpeningSavedResults: Bool {
        !isDemoMode && !hasHydratedPersistedState
    }

    /// Install history is on but hasn't been read yet, so a missing trace says
    /// nothing about a package. False once a collection has finished.
    var installHistoryNotReadYet: Bool {
        !isDemoMode && provenanceCollection
            && installHistoryReadAt == nil && provenanceByPackageId.isEmpty
    }

    // MARK: - Computed: AI setup

    /// True when the AI setup audit can see the user's settings (home folder
    /// granted), or in demo mode.
    var aiSetupAccessGranted: Bool {
        isDemoMode || provenanceAccessGranted
    }

    /// The audit to show, or nil when access was revoked or nothing has run.
    var aiSetupAudit: AgentConfigAudit? {
        aiSetupAccessGranted ? agentConfigAudit : nil
    }

    /// What the user's AI tools start (MCP servers, hooks), so those packages
    /// are never called unused or fine to remove. Empty without an audit.
    var programsInUse: ProgramsInUse {
        aiSetupAudit == nil ? .none : auditedProgramsInUse
    }

    /// Warning and critical findings, for the sidebar badge.
    var aiSetupAttentionCount: Int {
        aiSetupAudit.map(AISetupPresentation.attentionCount) ?? 0
    }

    // MARK: - Init

    init(
        dataDirectoryOverride: URL? = nil,
        provenancePersistenceOverride: ProvenancePersistenceClient? = nil,
        snapshotCaptureOverride: SnapshotCaptureOperation? = nil,
        snapshotListOverride: SnapshotListOperation? = nil,
        packageUserStatePersistenceOverride: PackageUserStatePersistenceClient? = nil,
        scannersOverride: ScannerFactory? = nil
    ) {
        scannerFactory = scannersOverride
        migrateLegacyDefaultsIfNeeded()
        snapshotCapture = snapshotCaptureOverride
        snapshotList = snapshotListOverride
        provenancePersistence = provenancePersistenceOverride
        packageUserStatePersistence = packageUserStatePersistenceOverride

        let defaultDataDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first?.appendingPathComponent("Installory", isDirectory: true)
        if let dir = dataDirectoryOverride ?? defaultDataDirectory {
            dataDirectory = dir
        } else {
            storageWarning = "Couldn't locate Application Support, so scan results won't be saved between launches."
        }

        folderAccess.loadPersistedBookmarks()
        restoreUIPreferences()
        restoreSettings()
        loadDescriptionStoreInBackground()

        // Allow App Review (or anyone) to launch straight into demo mode without
        // any clicks, via `-demo` or INSTALLORY_DEMO=1.
        if Self.demoLaunchRequested {
            enterDemoMode()
        }
    }

    // MARK: - Defaults migration

    /// Copies legacy `backshelf.*` keys to their `app.installory.*` equivalents
    /// the first time the renamed app launches. Old keys are left in place so a
    /// downgrade still finds its settings.
    private func migrateLegacyDefaultsIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: DefaultsKey.migrationCompleted) else { return }

        let pairs: [(legacy: String, current: String, kind: DefaultsKind)] = [
            ("backshelf.onboarding.completed",            DefaultsKey.onboardingCompleted,   .bool),
            ("backshelf.ui.sortOrder",                    DefaultsKey.sortOrder,             .string),
            ("backshelf.ui.sidebarSelection",             DefaultsKey.sidebarSelection,      .string),
            ("backshelf.settings.snapshotBeforeRemoval",  DefaultsKey.snapshotBeforeRemoval, .string),
            ("backshelf.settings.scanOnLaunch",           DefaultsKey.scanOnLaunch,          .bool),
            ("backshelf.firstScanSnapshotTaken",          DefaultsKey.firstScanTaken,        .bool),
            ("backshelf.settings.provenanceCollection",   DefaultsKey.provenanceCollection,  .bool),
        ]
        for pair in pairs {
            guard defaults.object(forKey: pair.legacy) != nil,
                  defaults.object(forKey: pair.current) == nil
            else { continue }
            switch pair.kind {
            case .bool:
                defaults.set(defaults.bool(forKey: pair.legacy), forKey: pair.current)
            case .string:
                if let value = defaults.string(forKey: pair.legacy) {
                    defaults.set(value, forKey: pair.current)
                }
            }
        }
        defaults.set(true, forKey: DefaultsKey.migrationCompleted)
    }
    private enum DefaultsKind { case bool, string }

    // MARK: - Demo mode actions

    /// Loads the bundled sample inventory and snapshots into memory and switches
    /// the app into demo mode. No filesystem, database, or network access occurs.
    func enterDemoMode() {
        stopInstallHistoryCollection()
        if isScanning { scanAfterDemo = true }
        beginNewSession()
        isDemoMode = true
        searchQuery = ""
        // Home first: the checkup is what sample data is meant to show.
        sidebarSelection = .dashboard
        selectedPackage = nil
        isCleanupMode = false
        selectedForCleanup = []
        // Real notes, projects and an imported setup don't belong in sample data.
        packageUserStates = [:]
        projectWorkspaces = []
        baselinePayload = nil
        packages = DemoData.packages()
        replaceDemoSnapshots(with: DemoData.snapshots())
        scanStatuses = [:]
        lastScanCompletedAt = Date()
        provenanceByPackageId = DemoData.demoProvenanceByPackageId()
        agentConfigAudit = DemoData.agentConfigAudit()
        agentConfigAuditedAt = Date()
        // Dismiss onboarding for the demo session without persisting the flag —
        // a developer who runs `-demo` once shouldn't permanently skip onboarding.
        onboardingCompleted = true
    }

    /// Leaves demo mode and restores the real (possibly empty) local state.
    func exitDemoMode() {
        beginNewSession()
        isDemoMode = false
        packageUserStates = [:]
        userStatesLoaded = false
        projectWorkspaces = []
        packages = []
        lastScanCompletedAt = nil
        snapshots = []
        loadedSnapshot = nil
        snapshotLoadRequestID = nil
        demoSnapshotDataByID = [:]
        scanStatuses = [:]
        selectedPackage = nil
        isCleanupMode = false
        selectedForCleanup = []
        searchQuery = ""
        sidebarSelection = .all
        provenanceByPackageId = [:]
        agentConfigAudit = nil
        agentConfigAuditedAt = nil
        onboardingCompleted = UserDefaults.standard.bool(forKey: DefaultsKey.onboardingCompleted)
        hasHydratedPersistedState = false
        let needsScan = scanAfterDemo
        scanAfterDemo = false
        Task {
            await hydratePersistedState()
            if needsScan {
                await refresh()
            } else {
                await autoScanIfNeeded()
            }
        }
    }

    /// Shared start of loading and leaving sample data. A scan that is still
    /// running notices the new session and stops without publishing anything,
    /// so its scanning state is cleared here on its behalf.
    private func beginNewSession() {
        let closing = selectedPackage.map { package in
            ClosingNote(
                packageID: package.id,
                state: packageUserStates[package.id],
                canSave: !isDemoMode && userStatesLoaded
            )
        }
        sessionGeneration &+= 1
        rescanRequested = false
        isScanning = false
        inFlightManagers = []
        cleanupResult = nil
        pendingRemovalPackages = nil
        selectedPackage = nil
        closingNote = closing
    }

    // MARK: - Computed: packages

    /// Package IDs the user has pinned. Used by the List and Table presentations
    /// to float pinned packages to the top after their own sort is applied.
    var pinnedIDs: Set<String> {
        Set(packageUserStates.filter { $0.value.isPinned }.map(\.key))
    }

    /// Order-preserving source shared by List and Table presentation. Each mode
    /// applies only its own persisted sort preference after filtering.
    ///
    /// Hidden packages stay out of the plain list but do match a search, which
    /// is how a package is found again to unhide it.
    var filteredPackageSource: [Package] {
        let isSearching = !searchQuery
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return packages
            .filter { isSearching || !isHidden($0.id) }
            .filtered(by: sidebarSelection, query: searchQuery)
    }

    // MARK: - Computed: package user annotations

    func userState(for packageID: String) -> PackageUserState? {
        packageUserStates[packageID]
    }

    func isHidden(_ packageID: String) -> Bool {
        packageUserStates[packageID]?.isHidden ?? false
    }

    func isPinned(_ packageID: String) -> Bool {
        packageUserStates[packageID]?.isPinned ?? false
    }

    func note(for packageID: String) -> String? {
        packageUserStates[packageID]?.note
    }

    var supportsInventoryViewMode: Bool {
        switch sidebarSelection {
        case nil, .all, .manager, .readOnly:
            true
        case .dashboard, .aiSetup, .duplicates, .orphans, .diskUsage, .aiInstalled, .skills, .projects, .snapshot:
            false
        }
    }

    func showInventory(as mode: InventoryViewMode) {
        guard supportsInventoryViewMode else { return }
        inventoryViewMode = mode
        persistUIPreferences()
    }

    var inventoryIndex: InventoryIndex {
        inventoryDerivedCache.index(for: packages)
    }

    func package(id: String) -> Package? {
        inventoryIndex.packagesByID[id]
    }

    var duplicateGroups: [DuplicateGroup] {
        inventoryDerivedCache.duplicateGroups(for: packages)
    }

    var multiLocationGroups: [MultiLocationGroup] {
        inventoryDerivedCache.multiLocationGroups(for: packages)
    }

    /// Explicitly-installed packages that have no in-inventory dependents within
    /// their own package manager. See ``DependencyAnalysis`` for caveats.
    var orphanedPackages: [Package] {
        inventoryDerivedCache.orphanedPackages(for: packages, programsInUse: programsInUse)
    }

    /// Agent skills — `.agentSkill` packages across every discovered tool root.
    var agentSkillPackages: [Package] {
        packages.filter { $0.manager == .agentSkill }
    }

    /// Review aggregate over the agent-skills inventory.
    var agentStackAnalysis: AgentStackAnalysis {
        inventoryDerivedCache.agentStackAnalysis(for: packages)
    }

    /// Reverse-dependency index over the installed package graph (what depends on what).
    var reverseDependencyIndex: ReverseDependencyIndex {
        inventoryDerivedCache.reverseDependencyIndex(for: packages)
    }

    /// Per-package removal-safety verdicts, keyed by package ID.
    var removalSafetyByPackageID: [String: RemovalSafetyVerdict] {
        inventoryDerivedCache.removalSafety(for: packages, programsInUse: programsInUse)
    }

    /// The removal-safety verdict for a single package.
    func removalSafety(for package: Package) -> RemovalSafetyVerdict {
        removalSafetyByPackageID[package.id]
            ?? RemovalSafetyVerdict(safety: .caution, reasons: [])
    }

    /// Packages whose provenance evidence indicates installation during an AI assistant session.
    /// Empty when provenance collection is off or no evidence is attributed to an AI session.
    var aiInstalledPackages: [Package] {
        guard isDemoMode || provenanceCollection else { return [] }
        return inventoryDerivedCache.aiInstalledPackages(
            for: packages,
            provenance: provenanceByPackageId
        )
    }

    var diskUsageSummary: DiskUsageSummary {
        inventoryDerivedCache.diskUsageSummary(for: packages)
    }

    /// IDs of packages the user has hidden from the inventory.
    var hiddenPackageIDs: Set<String> {
        Set(packageUserStates.filter { $0.value.isHidden }.map(\.key))
    }

    /// Ranked safe-to-remove candidates plus their combined reclaimable size.
    /// Hidden packages are never proposed.
    var freeUpSpaceBundle: FreeUpSpaceBundle {
        inventoryDerivedCache.freeUpSpaceBundle(
            for: packages,
            programsInUse: programsInUse,
            excludingPackageIDs: hiddenPackageIDs
        )
    }

    /// AI-attributed packages whose install date falls in the last seven days.
    func aiInstalledThisWeekCount(now: Date = Date()) -> Int {
        let cutoff = now.addingTimeInterval(-7 * 86_400)
        return aiInstalledPackages.filter { package in
            guard let installedAt = package.installedAt else { return false }
            return installedAt >= cutoff
        }.count
    }

    /// PATH components at app-launch time, earliest-searched first.
    ///
    /// A sandboxed GUI app may have a different PATH than the user's terminal;
    /// views that show PATH standings say so.
    static var launchPathComponents: [String] {
        (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)
    }

    /// Plain values for the Home checkup, built from current inventory state.
    ///
    /// The AI-tools and secrets rows come from the AI setup audit; both stay
    /// nil ("not checked") until it has run with the home folder granted.
    func checkupInput(
        pathComponents: [String] = AppCoordinator.launchPathComponents,
        now: Date = Date()
    ) -> CheckupInput {
        let bundle = freeUpSpaceBundle
        var gaps: [CheckupCoverageGap] = []
        if !isDemoMode, !provenanceAccessGranted {
            gaps.append(.homeFolderNotGranted)
        }
        if !isDemoMode {
            gaps += failedManagers.map { .other($0.0.displayName) }
        }
        // The bundle holds only the biggest few whose size is known. This counts
        // all of them, so "nothing to free up" is only said when that is so.
        let hidden = hiddenPackageIDs
        let verdicts = removalSafetyByPackageID
        let totalSafe = packages.lazy.filter { package in
            verdicts[package.id]?.safety == .safe
                && !hidden.contains(package.id)
                && package.isRemovalScriptEligible(strategy: .uninstall)
        }.count
        return CheckupInput(
            packageCount: packages.count,
            duplicateGroupCount: duplicateGroups.count,
            highSeverityDuplicateCount: duplicateAnalysis(pathComponents: pathComponents).active.count,
            reviewCandidateCount: orphanedPackages.count,
            aiInstalledThisWeekCount: aiInstalledThisWeekCount(now: now),
            agentFindings: aiSetupAudit.map(AISetupPresentation.checkupCounts),
            exposedSecretCount: aiSetupAudit?.literalSecretCount,
            unreadableSettingsFileCount: aiSetupAudit?.unreadableSettingsFileCount ?? 0,
            reclaimableBytes: bundle.totalReclaimableBytes,
            safeToRemoveCount: bundle.candidates.count,
            totalSafeToRemoveCount: totalSafe,
            coverageGaps: gaps
        )
    }

    /// The four Home checkup rows.
    var checkupRows: [CheckupRow] {
        Checkup.make(from: checkupInput())
    }

    /// Discovered project workspaces, oldest-touched first (unlnown dates last).
    var sortedProjectWorkspaces: [ProjectWorkspace] {
        ProjectWorkspaceAnalysis.sortedByStaleness(projectWorkspaces)
    }

    /// Workspaces whose last modification predates the staleness threshold.
    var staleProjectWorkspaces: [ProjectWorkspace] {
        let now = Date()
        return sortedProjectWorkspaces.filter {
            ProjectWorkspaceAnalysis.isStale($0, now: now)
        }
    }

    func duplicateAnalysis(pathComponents: [String]) -> DuplicateAnalysisState {
        inventoryDerivedCache.duplicateAnalysis(
            for: packages,
            pathComponents: pathComponents
        )
    }

    /// Packages the current sidebar section may include in a generated removal
    /// script under the current removal strategy. Search does not change this
    /// scope, so an explicit selection can remain checked while temporarily
    /// filtered from view.
    var cleanupPackagesForCurrentSection: [Package] {
        let strategy = removalStrategy
        return cleanupScopePackagesForCurrentSection
            .filter { $0.isRemovalScriptEligible(strategy: strategy) }
    }

    /// Visible packages in the current section that have a runnable removal
    /// command under at least one strategy. Cleanup Mode is offered when this
    /// is non-empty, so the strategy picker (shown only in Cleanup Mode) stays
    /// reachable even when the current strategy excludes every row.
    var cleanupScopePackagesForCurrentSection: [Package] {
        let candidates: [Package]
        switch sidebarSelection {
        case nil, .all:
            candidates = packages
        case .manager(let manager):
            candidates = packages.filter { $0.manager == manager }
        case .duplicates:
            let ids = Set(
                duplicateGroups.flatMap { $0.packages.map(\.id) }
                    + multiLocationGroups.flatMap { $0.packages.map(\.id) }
            )
            candidates = packages.filter { ids.contains($0.id) }
        case .orphans:
            candidates = orphanedPackages
        case .skills:
            candidates = packages.filter { $0.manager == .agentSkill }
        case .dashboard, .aiSetup, .readOnly, .diskUsage, .aiInstalled, .projects, .snapshot:
            candidates = []
        }
        return candidates
            .filter { !isHidden($0.id) }
            .filter(\.isRemovalScriptEligible)
    }

    var canEnterCleanupMode: Bool {
        !cleanupScopePackagesForCurrentSection.isEmpty
    }

    var selectedCleanupPackages: [Package] {
        cleanupPackagesForCurrentSection.filter { selectedForCleanup.contains($0.id) }
    }

    /// Prevents a selection made in one analysis from leaking into a script
    /// generated from another sidebar section.
    func reconcileCleanupSelectionForCurrentSidebar() {
        let eligibleIDs = Set(cleanupPackagesForCurrentSection.map(\.id))
        selectedForCleanup.formIntersection(eligibleIDs)
        if isCleanupMode, cleanupScopePackagesForCurrentSection.isEmpty {
            isCleanupMode = false
        }
    }

    /// Opens All Packages with the suggested packages ticked for cleanup. Clears
    /// the search first, so every ticked row is in the list the user sees.
    func reviewAndFreeUpSpace() {
        let ids = Set(freeUpSpaceBundle.candidates.map(\.package.id))
        searchQuery = ""
        sidebarSelection = .all
        selectedForCleanup = ids
        preselectedAsSafe = ids
        cleanupSelectionNotice = nil
        isCleanupMode = true
    }

    /// Unticks rows that Installory ticked as safe and that no longer are.
    private func dropPreselectionsThatAreNoLongerSafe() {
        guard !preselectedAsSafe.isEmpty else { return }
        let verdicts = removalSafetyByPackageID
        let dropped = preselectedAsSafe.filter { id in
            guard let verdict = verdicts[id] else { return true }
            return verdict.safety != .safe
        }
        guard !dropped.isEmpty else { return }
        let names = dropped.compactMap { package(id: $0)?.name }.sorted()
        selectedForCleanup.subtract(dropped)
        guard !names.isEmpty else { return }
        cleanupSelectionNotice = names.count == 1
            ? "The latest scan found that \(names[0]) may still be needed, so it was unticked."
            : "The latest scan found that \(names.joined(separator: ", ")) may still be needed, so they were unticked."
    }

    /// Test instrumentation for generation reuse and invalidation. The cache is
    /// observation-ignored, so reading these counters never drives UI updates.
    var inventoryDerivedComputationCounts: InventoryDerivedComputationCounts {
        inventoryDerivedCache.computationCounts
    }

    /// Drops cleanup/detail selections that no longer refer to a usable package
    /// after inventory replacement, then ensures the detail package belongs to
    /// the currently visible sidebar section.
    func reconcileInventorySelections() {
        dropPreselectionsThatAreNoLongerSafe()
        reconcileCleanupSelectionForCurrentSidebar()
        selectedPackage = selectedPackage.flatMap { package(id: $0.id) }
        reconcileSelectedPackageForCurrentSidebar()
    }

    /// Keeps the detail column consistent with the content column whenever the
    /// sidebar changes. Dedicated analysis sections have their own package sets;
    /// snapshots never display a live-inventory package detail.
    func reconcileSelectedPackageForCurrentSidebar() {
        guard let selectedPackage = selectedPackage.flatMap({ package(id: $0.id) }) else {
            self.selectedPackage = nil
            return
        }
        self.selectedPackage = selectedPackage
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchesSearch = query.isEmpty || selectedPackage.matchesSearchQuery(query)

        let remainsVisible: Bool
        switch sidebarSelection {
        case nil, .all:
            remainsVisible = matchesSearch
        case .manager(let manager):
            remainsVisible = selectedPackage.manager == manager && matchesSearch
        case .readOnly:
            remainsVisible = selectedPackage.isReadOnly && matchesSearch
        case .duplicates:
            let duplicateIDs = Set(
                duplicateGroups
                    .filter { group in
                        query.isEmpty || group.packages.contains { $0.matchesSearchQuery(query) }
                    }
                    .flatMap { $0.packages.map(\.id) }
                    + multiLocationGroups
                        .filter { group in
                            query.isEmpty || group.packages.contains { $0.matchesSearchQuery(query) }
                        }
                        .flatMap { $0.packages.map(\.id) }
            )
            remainsVisible = duplicateIDs.contains(selectedPackage.id)
        case .orphans:
            remainsVisible = matchesSearch
                && orphanedPackages.contains { $0.id == selectedPackage.id }
        case .diskUsage:
            remainsVisible = diskUsageSummary.largestPackages.contains {
                $0.id == selectedPackage.id
            }
        case .aiInstalled:
            remainsVisible = matchesSearch
                && aiInstalledPackages.contains { $0.id == selectedPackage.id }
        case .skills:
            remainsVisible = matchesSearch
                && packages.contains { $0.id == selectedPackage.id && $0.manager == .agentSkill }
        case .dashboard, .aiSetup, .projects, .snapshot:
            remainsVisible = false
        }

        if !remainsVisible {
            self.selectedPackage = nil
        }
    }

    // MARK: - Computed: directories

    var grantedDirectories: [GrantedDirectory] {
        folderAccess.grantedBookmarks().map {
            GrantedDirectory(path: $0.path, bookmark: $0.bookmark)
        }
    }

    var ungrantedCanonicalDirectories: [CanonicalDirectory] {
        return CanonicalDirectory.all(isAppleSilicon: isAppleSilicon)
            .filter { folderAccess.grantedPath(covering: $0.path) == nil }
    }

    // MARK: - Computed: status

    var statusSummary: String {
        if isScanning {
            let names = inFlightManagers.map(\.displayName).sorted()
            return names.isEmpty ? "Scanning…" : "Scanning \(names.joined(separator: ", "))…"
        }
        let pkgs = packages.count
        let managers = Set(packages.map(\.manager)).count
        if pkgs == 0 {
            return "Ready — no packages scanned yet."
        }
        let pkgWord = pkgs == 1 ? "package" : "packages"
        let mgrWord = managers == 1 ? "manager" : "managers"
        return "\(pkgs) \(pkgWord) across \(managers) \(mgrWord)."
    }

    var lastScanSummary: String? { lastScanSummary(relativeTo: Date()) }

    /// "Last scanned …" relative to `now`, so a ticking view can re-render it.
    func lastScanSummary(relativeTo now: Date) -> String? {
        Self.lastScanSummary(for: lastScanCompletedAt, relativeTo: now)
    }

    static func lastScanSummary(for date: Date?, relativeTo now: Date) -> String? {
        guard let date else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Last scanned \(formatter.localizedString(for: date, relativeTo: now))"
    }

    /// Per-manager status entries (managers that ran or were skipped/failed),
    /// sorted by display name. Used by the "Scan coverage" view.
    var scanCoverage: [(manager: PackageManager, status: ScannerStatus)] {
        scanStatuses
            .map { ($0.key, $0.value) }
            .sorted { $0.0.displayName < $1.0.displayName }
    }

    /// Managers whose last scan failed or timed out. Used by the aggregated
    /// "Some scans failed" banner above the package list.
    var failedManagers: [(PackageManager, String)] {
        scanStatuses.compactMap { (manager, status) -> (PackageManager, String)? in
            switch status {
            case .failed(let reason, _): return (manager, reason)
            case .timedOut:              return (manager, "Scan timed out")
            default:                     return nil
            }
        }
        .sorted { $0.0.displayName < $1.0.displayName }
    }

    // MARK: - Actions

    /// Toggles a package's hidden flag. Hidden packages drop out of the
    /// inventory list and are never proposed for cleanup, but stay tracked so
    /// the flag can be undone from package detail.
    func toggleHidden(_ packageID: String) {
        let existing = packageUserStates[packageID]
        updateUserState(
            packageID: packageID,
            isHidden: !(existing?.isHidden ?? false),
            isPinned: existing?.isPinned ?? false,
            note: existing?.note
        )
    }

    /// Toggles a package's pinned flag, which pins it to the top of the
    /// inventory list regardless of sort order.
    func togglePinned(_ packageID: String) {
        let existing = packageUserStates[packageID]
        updateUserState(
            packageID: packageID,
            isHidden: existing?.isHidden ?? false,
            isPinned: !(existing?.isPinned ?? false),
            note: existing?.note
        )
    }

    /// Sets (or clears, when `note` is empty) the free-form note attached to a
    /// package.
    /// Saves an unsaved note draft (same path as Save Note) when it differs
    /// from the stored note. Called when the detail view goes away, because
    /// `.id(package.id)` resets the draft on selection change. A whitespace-only
    /// draft counts as "no note", so clearing a note saves but an untouched
    /// empty draft writes nothing.
    @discardableResult
    func saveNoteDraftIfChanged(_ draft: String, for packageID: String) -> Bool {
        if let closing = closingNote, closing.packageID == packageID {
            // Sample data was just loaded or left. A real draft goes to disk
            // without showing up in the sample; a sample draft is dropped.
            closingNote = nil
            guard closing.canSave, Self.noteDraft(draft, differsFrom: closing.state?.note) else {
                return false
            }
            saveUserState(PackageUserState(
                packageId: packageID,
                isHidden: closing.state?.isHidden ?? false,
                isPinned: closing.state?.isPinned ?? false,
                note: Self.storedNote(from: draft),
                updatedAt: Date()
            ))
            return true
        }
        guard Self.noteDraft(draft, differsFrom: note(for: packageID)) else { return false }
        setNote(draft, for: packageID)
        return true
    }

    /// What the note field should hold when the saved note changes under it, as
    /// happens when notes could only be read after a refresh. An untouched field
    /// follows the saved note, because an empty one would otherwise erase it
    /// when it closes. Text typed meanwhile is added to the saved note.
    static func noteDraft(_ draft: String, savedNoteChangedFrom old: String, to new: String) -> String {
        if draft == old { return new }
        guard storedNote(from: old) == nil, storedNote(from: new) != nil,
              storedNote(from: draft) != nil, draft != new
        else { return draft }
        return new + "\n" + draft
    }

    private static func noteDraft(_ draft: String, differsFrom note: String?) -> Bool {
        let stored = note ?? ""
        return draft != stored
            && !(storedNote(from: draft) == nil && storedNote(from: stored) == nil)
    }

    /// A blank note is stored as no note.
    private static func storedNote(from draft: String) -> String? {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : draft
    }

    func setNote(_ note: String, for packageID: String) {
        let existing = packageUserStates[packageID]
        updateUserState(
            packageID: packageID,
            isHidden: existing?.isHidden ?? false,
            isPinned: existing?.isPinned ?? false,
            note: Self.storedNote(from: note)
        )
    }

    private func updateUserState(
        packageID: String,
        isHidden: Bool,
        isPinned: Bool,
        note: String?
    ) {
        guard isDemoMode || userStatesLoaded || packageUserStatePersistence == nil else {
            actionError = "Installory couldn\u{2019}t read your saved notes, pins and hidden packages, so this change wasn\u{2019}t made. What you saved before is untouched. Refresh to try again."
            return
        }
        let state = PackageUserState(
            packageId: packageID,
            isHidden: isHidden,
            isPinned: isPinned,
            note: note,
            updatedAt: Date()
        )
        packageUserStates[packageID] = state
        if isHidden { selectedForCleanup.remove(packageID) }
        // Sample data stays in memory.
        if !isDemoMode { saveUserState(state) }
    }

    /// Saves one annotation after any earlier save has finished, so the newest
    /// change is always the one that stays.
    private func saveUserState(_ state: PackageUserState) {
        guard let client = packageUserStatePersistence else { return }
        let previous = userStateWriteTask
        userStateWriteTask = Task { [weak self] in
            await previous?.value
            do {
                try await client.upsert(state)
            } catch {
                self?.storageWarning = "Couldn't save your latest pin, note or hidden package to the local cache, so it won't be remembered next launch."
            }
        }
    }

    /// Reads the saved annotations into memory. Returns false when the read
    /// failed. Nothing is published once `session` is over.
    private func loadUserStates(session: Int) async -> Bool {
        guard let client = packageUserStatePersistence else { return true }
        await userStateWriteTask?.value
        do {
            let loaded = try await client.fetchAll()
            guard session == sessionGeneration else { return true }
            packageUserStates = Dictionary(
                loaded.map { ($0.packageId, $0) },
                uniquingKeysWith: { _, newest in newest }
            )
            userStatesLoaded = true
            return true
        } catch {
            return false
        }
    }

    /// Opens and migrates the SQLite cache away from MainActor. The task is
    /// shared by every caller so launch hydration and an early user action can
    /// never race two database initializations.
    private func initializePersistenceIfNeeded() async -> Bool {
        if database != nil { return true }
        guard let directory = dataDirectory else { return false }

        if persistenceInitializationTask == nil {
            // The cache gates visible launch state, so create its pool at
            // user-initiated QoS while still keeping migration off MainActor.
            // GRDB's internal queues inherit this context; utility QoS here can
            // otherwise trigger priority inversion when the UI awaits a read.
            persistenceInitializationTask = Task.detached(priority: .userInitiated) {
                do {
                    try FileManager.default.createDirectory(
                        at: directory,
                        withIntermediateDirectories: true
                    )
                    let (database, damagedCopy) = try Database.openReplacingDamaged(directory: directory)
                    return .ready(PersistenceResources(
                        database: database,
                        damagedCopyName: damagedCopy?.lastPathComponent,
                        packageDAO: PackageDAO(database: database),
                        scanRunDAO: ScanRunDAO(database: database),
                        snapshotManager: SnapshotManager(database: database),
                        provenanceDAO: ProvenanceDAO(database: database),
                        packageUserStateDAO: PackageUserStateDAO(database: database)
                    ))
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
        }

        guard let result = await persistenceInitializationTask?.value else {
            return false
        }
        if database != nil { return true }

        switch result {
        case .ready(let resources):
            database = resources.database
            packageDAO = resources.packageDAO
            scanRunDAO = resources.scanRunDAO
            snapshotManager = resources.snapshotManager
            if snapshotCapture == nil {
                let manager = resources.snapshotManager
                snapshotCapture = { packages, reason, note in
                    try await manager.capture(
                        packages: packages,
                        reason: reason,
                        note: note
                    )
                }
            }
            if snapshotList == nil {
                let manager = resources.snapshotManager
                snapshotList = { try await manager.list() }
            }
            if provenancePersistence == nil {
                provenancePersistence = ProvenancePersistenceClient(
                    dao: resources.provenanceDAO
                )
            }
            if packageUserStatePersistence == nil {
                packageUserStatePersistence = PackageUserStatePersistenceClient(
                    dao: resources.packageUserStateDAO
                )
            }
            storageWarning = nil
            if let name = resources.damagedCopyName {
                // An alert, because the next scan clears `storageWarning`.
                actionError = "Installory\u{2019}s saved data was damaged, so it started a new file. Notes and snapshots that could still be read were copied over; anything else from before is not shown. The old file is kept as \(name)."
            }
            return true
        case .failed(let reason):
            storageWarning = "Couldn't open the local cache, so scan results won't be saved between launches. \(reason)"
            return false
        }
    }

    /// Loads every persisted UI surface independently of the scan-on-launch
    /// preference. Opening/migrating SQLite and reads that can block use a
    /// detached task; actor-backed snapshot/provenance reads suspend MainActor.
    func hydratePersistedState() async {
        guard !isDemoMode else { return }
        // Join a load that is already running. It stops early when sample data
        // was loaded meanwhile, so check again afterwards.
        while isHydratingPersistedState {
            await withCheckedContinuation { continuation in
                hydrationWaiters.append(continuation)
            }
        }
        guard !isDemoMode, !hasHydratedPersistedState else { return }
        let session = sessionGeneration
        isHydratingPersistedState = true
        defer {
            isHydratingPersistedState = false
            let waiters = hydrationWaiters
            hydrationWaiters.removeAll(keepingCapacity: true)
            for waiter in waiters {
                waiter.resume()
            }
        }

        let isPersistenceReady = await initializePersistenceIfNeeded()
        guard session == sessionGeneration else { return }
        guard isPersistenceReady else {
            hasHydratedPersistedState = true
            return
        }

        var failures: [String] = []

        // Before the packages: once they show, they can be pinned or hidden.
        let areUserStatesRead = await loadUserStates(session: session)
        if !areUserStatesRead {
            failures.append("notes, pins and hidden packages")
        }
        guard session == sessionGeneration else { return }

        if let dao = packageDAO {
            do {
                let loaded = try await Task.detached(priority: .utility) {
                    try dao.loadAll()
                }.value
                guard session == sessionGeneration else { return }
                inventoryLoadFailed = false
                packages = loaded
                reconcileInventorySelections()
            } catch {
                inventoryLoadFailed = true
                failures.append("package inventory")
            }
        }

        if let dao = scanRunDAO {
            do {
                let loaded = try await Task.detached(priority: .utility) {
                    try dao.mostRecentCompletedAt()
                }.value
                guard session == sessionGeneration else { return }
                lastScanCompletedAt = loaded
            } catch {
                failures.append("last scan date")
            }
        }

        if let snapshotList {
            do {
                let loaded = try await snapshotList()
                guard session == sessionGeneration else { return }
                replaceSnapshotSummaries(with: loaded)
            } catch {
                failures.append("snapshots")
            }
        }

        if let persistence = provenancePersistence {
            do {
                let loaded = try await persistence.fetchAll()
                guard session == sessionGeneration else { return }
                provenanceByPackageId = Dictionary(
                    loaded.map { ($0.packageId, $0) },
                    uniquingKeysWith: { _, newest in newest }
                )
            } catch {
                failures.append("install history")
            }
        }

        guard session == sessionGeneration else { return }
        hasHydratedPersistedState = true
        if failures.isEmpty {
            storageWarning = nil
        } else {
            storageWarning = "Couldn't load \(failures.joined(separator: ", ")) from the local cache. Your on-disk data was left unchanged."
        }
    }

    func autoScanIfNeeded() async {
        guard !isDemoMode else { return }
        await hydratePersistedState()
        guard folderAccess.hasAnyGrant, scanOnLaunch else { return }
        if let last = lastScanCompletedAt, Date().timeIntervalSince(last) < Self.autoScanCooldown {
            return
        }
        // "Scan on launch" means a real rescan (cooldown-gated above); the
        // saved inventory from hydration is shown until it finishes.
        await scan()
        await refreshSnapshots()
    }

    /// Loads a setup file or a JSON inventory that Installory saved on another
    /// Mac (sandbox read access is granted by the open panel).
    func importBaseline(from url: URL) async throws {
        let payload = try await Task.detached(priority: .userInitiated) {
            try Baseline.load(contentsOf: url)
        }.value
        baselinePayload = payload
        actionError = nil
    }

    /// Drops the imported baseline; the live inventory is unchanged.
    func clearBaseline() {
        baselinePayload = nil
    }

    /// Presents an open panel (granting sandbox read access) and imports the
    /// chosen file as the comparison baseline. True when one was imported.
    @discardableResult
    func pickBaselineFile() async -> Bool {
        let panel = NSOpenPanel()
        panel.title = "Import Saved Setup"
        panel.message = "Choose a setup file or a JSON inventory saved by Installory on another Mac."
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        // The open panel grants the sandbox read access for the selected file.
        defer { url.stopAccessingSecurityScopedResource() }
        do {
            try await importBaseline(from: url)
            return true
        } catch {
            actionError = "Couldn\u{2019}t import the saved setup. \(error.localizedDescription)"
            return false
        }
    }

    /// Saves this Mac's packages to a file another Mac can compare against.
    @discardableResult
    func saveSetup() async -> URL? {
        let panel = NSSavePanel()
        panel.title = "Save This Setup"
        panel.nameFieldStringValue = isDemoMode
            ? "installory-sample-setup.json"
            : Baseline.suggestedFileName
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        // NSSavePanel implicitly starts security-scoped access for its URL.
        defer { url.stopAccessingSecurityScopedResource() }
        let setupPackages = packages
        do {
            try await Task.detached(priority: .utility) {
                try Baseline.fileContents(for: setupPackages).write(to: url, options: .atomic)
            }.value
            actionError = nil
            return url
        } catch {
            actionError = "Couldn\u{2019}t save the setup to \(url.lastPathComponent). \(error.localizedDescription)"
            return nil
        }
    }

    func refresh() async {
        // There is nothing on disk to read for sample data. Only the "last
        // scanned" times change; the user stays where they are.
        guard !isDemoMode else {
            lastScanCompletedAt = Date()
            agentConfigAuditedAt = Date()
            return
        }
        await hydratePersistedState()
        if !isDemoMode, !userStatesLoaded {
            _ = await loadUserStates(session: sessionGeneration)
        }
        await scan(userInitiated: true)
        await refreshSnapshots()
    }

    /// Rescan just one manager, leaving the rest of the inventory in place.
    /// Useful after the user fixes a perms issue or grants a new directory.
    func rescan(manager: PackageManager) async {
        guard !isDemoMode, !isScanning else { return }
        let session = sessionGeneration
        isScanning = true
        inFlightManagers = [manager]
        defer {
            if session == sessionGeneration {
                isScanning = false
                inFlightManagers = []
            }
        }
        await cancelInstallHistoryCollection()
        guard session == sessionGeneration else { return }
        // Restart install history for the updated inventory on every exit;
        // runs after packageDAO.replaceAll below, so FK constraints hold.
        defer {
            if session == sessionGeneration { startInstallHistoryCollection() }
        }

        var accessedURLs: [URL] = []
        for (_, data) in folderAccess.grantedBookmarks() {
            if let url = folderAccess.startAccessing(data) {
                accessedURLs.append(url)
            }
        }
        defer { for url in accessedURLs { folderAccess.stopAccessing(url) } }

        guard let scanner = scanner(for: manager, grantedURLs: accessedURLs) else { return }
        let coordinator = ScanCoordinator(scanners: [scanner], lastKnown: packages)
        let managedManagers = scanner.managedPackageManagers

        // Build into a local array so `packages` changes exactly once, as `scan()`
        // does. Mutating it twice inside the event loop flickers the list.
        var updated = packages
        var updatedStatuses = scanStatuses
        for await event in await coordinator.scan() {
            if case let .scannerFinished(_, status, pkgs) = event {
                for managedManager in managedManagers {
                    updatedStatuses[managedManager] = partitionStatus(
                        status,
                        for: managedManager,
                        packages: pkgs
                    )
                }
                updated = ScanInventoryReconciler.reconcile(
                    existing: updated,
                    scanned: pkgs,
                    managedManagers: managedManagers,
                    status: status
                )
            }
        }
        guard !Task.isCancelled, session == sessionGeneration else { return }
        packages = updated
        scanStatuses = updatedStatuses
        reconcileInventorySelections()
        lastScanCompletedAt = Date()
        if let dao = packageDAO {
            let persistedPackages = packages
            do {
                try await Task.detached(priority: .utility) {
                    try dao.replaceAll(with: persistedPackages)
                }.value
                storageWarning = nil
            } catch {
                storageWarning = "Couldn't save the latest scan to the local cache, so it won't be remembered next launch."
            }
        }
    }

    @discardableResult
    func grantDirectory(suggestedPath: String) async -> Bool {
        await requestFolder(URL(fileURLWithPath: suggestedPath))
    }

    @discardableResult
    func grantCustomDirectory() async -> Bool {
        await requestFolder(nil)
    }

    /// Asks for one folder, then scans it. During a scan, `refresh()` makes the
    /// running scan go round again, so the new folder is never left out.
    private func requestFolder(_ suggestedURL: URL?) async -> Bool {
        guard await folderAccess.requestAccess(to: suggestedURL) != nil else {
            if folderAccess.lastRequestFailed {
                actionError = "Couldn\u{2019}t keep access to that folder. Try allowing it again."
            }
            return false
        }
        if isDemoMode { scanAfterDemo = true }
        Task { await refresh() }
        return true
    }

    /// Takes back one folder. Packages found in it stay listed, because a
    /// folder that can't be read says nothing about what is installed there.
    /// Projects go, since Installory can no longer open them.
    func removeFolderAccess(path: String) {
        let coveredHome = provenanceAccessGranted
        folderAccess.remove(path: path)
        if coveredHome, !provenanceAccessGranted {
            stopInstallHistoryCollection()
        }
        projectWorkspaces.removeAll { folderAccess.grantedPath(covering: $0.path.path) == nil }
        if isScanning { rescanRequested = true }
    }

    func persistUIPreferences() {
        UserDefaults.standard.set(sortOrder.rawValue, forKey: DefaultsKey.sortOrder)
        InventoryPresentationPreferences(
            viewMode: inventoryViewMode,
            tableSortOrder: tableSortOrder
        ).persist(
            to: UserDefaults.standard,
            viewModeKey: DefaultsKey.inventoryViewMode,
            tableSortOrderKey: DefaultsKey.tableSortOrder
        )
        if let sel = sidebarSelection, case .snapshot = sel {
            return  // do not persist snapshot selection — the ID may not exist on next launch
        }
        if let sel = sidebarSelection {
            UserDefaults.standard.set(sel.userDefaultsKey, forKey: DefaultsKey.sidebarSelection)
        }
    }

    func persistSettings() {
        UserDefaults.standard.set(
            snapshotBeforeRemoval.rawValue,
            forKey: DefaultsKey.snapshotBeforeRemoval
        )
        UserDefaults.standard.set(
            removalStrategy.rawValue,
            forKey: DefaultsKey.removalStrategy
        )
        UserDefaults.standard.set(scanOnLaunch, forKey: DefaultsKey.scanOnLaunch)
        UserDefaults.standard.set(provenanceCollection, forKey: DefaultsKey.provenanceCollection)
    }

    func completeOnboarding() {
        onboardingCompleted = true
        UserDefaults.standard.set(true, forKey: DefaultsKey.onboardingCompleted)
        // Scans during the guide don't take the first snapshot, because more
        // folders may still be allowed. A running scan takes it when it ends.
        if !isScanning {
            Task { await captureAutomaticFirstScanSnapshotIfNeeded() }
        }
    }

    // MARK: - Rating prompt

    private static var currentAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Records today as a launch day (used only to gate the rating prompt).
    func recordLaunchDay(now: Date = Date()) {
        guard !isDemoMode else { return }
        let defaults = UserDefaults.standard
        let days = defaults.stringArray(forKey: DefaultsKey.launchDays) ?? []
        let updated = ReviewPromptPolicy.recording(
            day: ReviewPromptPolicy.dayKey(for: now),
            in: days
        )
        if updated != days {
            defaults.set(updated, forKey: DefaultsKey.launchDays)
        }
    }

    /// Asks for a rating after a completed real scan when the policy allows,
    /// and remembers the version so it happens at most once per release.
    private func requestReviewIfAppropriate() {
        let defaults = UserDefaults.standard
        let version = Self.currentAppVersion
        let rows = checkupRows
        let context = ReviewPromptPolicy.Context(
            isDemoMode: isDemoMode,
            onboardingCompleted: onboardingCompleted,
            scanCompleted: lastScanCompletedAt != nil && !packages.isEmpty,
            distinctLaunchDays: (defaults.stringArray(forKey: DefaultsKey.launchDays) ?? []).count,
            reclaimableBytes: freeUpSpaceBundle.totalReclaimableBytes,
            checkupAllGood: rows.allSatisfy { $0.status == .good },
            noScanProblems: !scanStatuses.values.contains { status in
                switch status {
                case .failed, .timedOut: true
                case .succeeded, .skipped: false
                }
            },
            currentVersion: version,
            lastPromptedVersion: defaults.string(forKey: DefaultsKey.lastReviewPromptVersion)
        )
        guard ReviewPromptPolicy.shouldRequestReview(context) else { return }
        defaults.set(version, forKey: DefaultsKey.lastReviewPromptVersion)
        reviewRequestToken &+= 1
    }

    // MARK: - Agent prompts

    /// Prompt builder for `agent`, rendering home paths as `~`.
    func promptBuilder(for agent: PromptAgent) -> AgentPromptBuilder {
        AgentPromptBuilder(agent: agent, homeDirectory: UserHome.directory)
    }

    /// "Here's my setup" prompt built from the same Markdown the environment
    /// report export writes.
    func setupPrompt(for agent: PromptAgent, now: Date = Date()) -> AgentPrompt {
        let report = Self.sampleDataLine(isDemoMode) + EnvironmentReportRenderer().render(
            packages: packages,
            duplicateGroups: duplicateGroups,
            orphans: orphanedPackages,
            now: now
        )
        return promptBuilder(for: agent).setupPrompt(environmentReport: report)
    }

    /// First line of anything exported from sample data.
    private static func sampleDataLine(_ isSample: Bool) -> String {
        isSample ? "> This is Installory\u{2019}s sample data, not a real Mac.\n\n" : ""
    }

    /// Copies the setup prompt and shows a short confirmation (menu command).
    func copySetupPrompt(for agent: PromptAgent) {
        PromptClipboard.copy(setupPrompt(for: agent).body)
        showClipboardNotice("Copied your setup for \(agent.displayName ?? "your AI assistant")")
    }

    func showClipboardNotice(_ message: String) {
        clipboardNotice = message
        clipboardNoticeTask?.cancel()
        clipboardNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.clipboardNotice = nil
        }
    }

    /// Re-show the onboarding sheet on next view appearance. Used by Settings.
    func resetOnboarding() {
        onboardingCompleted = false
        UserDefaults.standard.set(false, forKey: DefaultsKey.onboardingCompleted)
    }

    /// Reveals the local data directory (Application Support/Installory inside the
    /// sandbox container) in Finder
    /// so users can see exactly what Installory persists.
    func revealDataFolder() {
        guard let dir = dataDirectory else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    /// Checks an external package path only while its narrowest covering
    /// security-scoped bookmark is active.
    func packageInstallPathExists(at installPath: URL) -> Bool {
        folderAccess.grantedItemExists(at: installPath)
    }

    /// Whether a package path is there, gone, or simply not visible to
    /// Installory because no allowed folder covers it.
    func packageInstallPathStatus(at installPath: URL) -> InstallPathStatus {
        folderAccess.itemStatus(at: installPath)
    }

    /// Reveals an external package path without extending or persisting access.
    @discardableResult
    func revealPackageInstallPath(at installPath: URL) -> Bool {
        folderAccess.revealGrantedItemInFinder(at: installPath)
    }

    /// Renders and writes a Markdown environment report to a user-chosen path.
    @discardableResult
    func exportEnvironmentReport() async -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export Environment Report"
        let sampleLine = Self.sampleDataLine(isDemoMode)
        panel.nameFieldStringValue = isDemoMode
            ? "installory-sample-environment-report.md"
            : "installory-environment-report.md"
        if let type = UTType(filenameExtension: "md") {
            panel.allowedContentTypes = [type]
        }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        // NSSavePanel implicitly starts security-scoped access for its URL.
        defer { url.stopAccessingSecurityScopedResource() }
        let exportPackages = packages
        let exportDuplicateGroups = duplicateGroups
        let exportOrphans = orphanedPackages
        let exportDate = Date()
        do {
            try await Task.detached(priority: .utility) {
                let content = sampleLine + EnvironmentReportRenderer().render(
                    packages: exportPackages,
                    duplicateGroups: exportDuplicateGroups,
                    orphans: exportOrphans,
                    now: exportDate
                )
                try content.write(to: url, atomically: true, encoding: .utf8)
            }.value
            actionError = nil
            return url
        } catch {
            actionError = "Couldn't write the environment report to \(url.lastPathComponent). \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func exportInventory(format: InventoryExporter.Format) async -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export Inventory"
        let sampleName = isDemoMode ? "sample-" : ""
        panel.nameFieldStringValue = "installory-\(sampleName)inventory.\(format.fileExtension)"
        if let type = UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        // NSSavePanel implicitly starts security-scoped access for its URL.
        defer { url.stopAccessingSecurityScopedResource() }
        let exportPackages = packages
        do {
            try await Task.detached(priority: .utility) {
                let content = InventoryExporter().export(exportPackages, format: format)
                try content.write(to: url, atomically: true, encoding: .utf8)
            }.value
            actionError = nil
            return url
        } catch {
            actionError = "Couldn't write the inventory to \(url.lastPathComponent). \(error.localizedDescription)"
            return nil
        }
    }

    func refreshSnapshots() async {
        // Demo snapshots live only in memory — never overwrite them from the DB.
        guard !isDemoMode else { return }
        guard let snapshotList else { return }
        do {
            let refreshed = try await snapshotList()
            guard !isDemoMode, !Task.isCancelled else { return }
            replaceSnapshotSummaries(with: refreshed)
        } catch is CancellationError {
            return
        } catch {
            // Preserve the last known list. A transient read error must not make
            // durable snapshots appear deleted.
            storageWarning = "Couldn't refresh saved snapshots from the local cache. Your existing snapshot list was preserved."
        }
    }

    /// Loads one full snapshot payload on demand. A request token prevents a
    /// slower prior selection from replacing a newer one after actor reentrancy.
    func loadSnapshot(id: UUID) async -> Snapshot? {
        snapshotLoadRequestID = id

        guard snapshots.contains(where: { $0.id == id }) else {
            if loadedSnapshot?.id == id {
                loadedSnapshot = nil
            }
            return nil
        }
        if loadedSnapshot?.id == id {
            return loadedSnapshot
        }

        let loaded: Snapshot?
        if isDemoMode {
            loaded = demoSnapshotDataByID[id].flatMap {
                try? JSONDecoder().decode(Snapshot.self, from: $0)
            }
        } else if let manager = snapshotManager {
            loaded = try? await manager.snapshot(id: id)
        } else {
            loaded = nil
        }

        guard snapshotLoadRequestID == id,
              snapshots.contains(where: { $0.id == id }) else {
            return nil
        }
        loadedSnapshot = loaded
        return loaded
    }

    func captureManualSnapshot() async {
        // In demo mode, capture a snapshot in memory so the flow is demonstrable
        // without writing to the database.
        if isDemoMode {
            insertDemoSnapshot(DemoData.makeSnapshot(reason: .manual, from: packages))
            return
        }
        guard let capture = snapshotCapture else {
            actionError = "Couldn't take a snapshot: the local cache isn't available."
            return
        }
        do {
            _ = try await capture(packages, .manual, nil)
            actionError = nil
        } catch {
            actionError = "Couldn't take a snapshot. \(error.localizedDescription)"
        }
        await refreshSnapshots()
    }

    /// Captures the automatic first-scan snapshot and records the preference
    /// only after the snapshot has been durably inserted. A missing cache or a
    /// write failure leaves the preference false so a later scan can retry.
    func captureAutomaticFirstScanSnapshotIfNeeded() async {
        guard !isDemoMode,
              !packages.isEmpty,
              !UserDefaults.standard.bool(forKey: DefaultsKey.firstScanTaken),
              let capture = snapshotCapture else {
            return
        }

        do {
            _ = try await capture(packages, .autoFirstScan, nil)
            UserDefaults.standard.set(true, forKey: DefaultsKey.firstScanTaken)
            await refreshSnapshots()
        } catch {
            // The next successful scan retries. Do not claim a snapshot exists
            // when the database write did not complete.
        }
    }

    // MARK: - Removal flow

    /// Entry point for all per-package removal. Checks the snapshot preference
    /// and either proceeds immediately or raises pending-removal state so RootView
    /// can present the snapshot-choice sheet. Both the detail pane and the row
    /// context menu call this method — one code path regardless of entry point.
    func requestRemoval(_ packages: [Package]) async {
        guard !packages.isEmpty else { return }
        switch snapshotBeforeRemoval {
        case .always:
            await generateAndShowCleanupScript(packages: packages, captureSnapshot: true)
        case .never:
            await generateAndShowCleanupScript(packages: packages, captureSnapshot: false)
        case .ask:
            pendingRemovalPackages = packages
        }
    }

    /// Called by SnapshotChoiceSheet when the user answers the snapshot question.
    /// Clears the pending state (dismisses the sheet), optionally persists the choice,
    /// then proceeds to script generation.
    ///
    /// The pending state is cleared only after the script exists, so the sheet
    /// stays up and swaps from the question to the script without a dismissal
    /// in between. The packages come from the sheet, never from the current
    /// selection, so a scan landing meanwhile cannot change what is removed.
    func confirmRemoval(packages: [Package], takeSnapshot: Bool, remember: Bool) async {
        guard !isPreparingRemovalScript else { return }
        // A choice made while trying sample data must not change what happens
        // to a real removal later.
        if remember, !isDemoMode {
            snapshotBeforeRemoval = takeSnapshot ? .always : .never
            persistSettings()
        }
        isPreparingRemovalScript = true
        await prepareCleanupResult(packages: packages, captureSnapshot: takeSnapshot)
        isPreparingRemovalScript = false
        pendingRemovalPackages = nil
    }

    /// Called when the user dismisses the snapshot-choice sheet without choosing.
    func cancelRemoval() {
        guard !isPreparingRemovalScript else { return }
        pendingRemovalPackages = nil
    }

    /// Generates a cleanup script, optionally capturing a snapshot first. A
    /// second press while the first is still at work does nothing.
    func generateAndShowCleanupScript(packages packagesToRemove: [Package], captureSnapshot: Bool) async {
        guard !packagesToRemove.isEmpty, !isPreparingRemovalScript else { return }
        isPreparingRemovalScript = true
        await prepareCleanupResult(packages: packagesToRemove, captureSnapshot: captureSnapshot)
        isPreparingRemovalScript = false
    }

    private func prepareCleanupResult(packages packagesToRemove: [Package], captureSnapshot: Bool) async {
        guard !packagesToRemove.isEmpty else { return }
        // Both can change while the snapshot is being saved.
        let session = sessionGeneration
        let strategy = removalStrategy

        var snapshotCtx: SnapshotContext? = nil
        var snapshotFailed = false
        if captureSnapshot, isDemoMode {
            let snap = DemoData.makeSnapshot(reason: .preCleanup, from: packagesToRemove)
            if insertDemoSnapshot(snap) {
                snapshotCtx = SnapshotContext(id: snap.id, createdAt: snap.createdAt)
            } else {
                snapshotFailed = true
            }
        } else if captureSnapshot {
            if let capture = snapshotCapture {
                if let snap = try? await capture(packagesToRemove, .preCleanup, nil) {
                    snapshotCtx = SnapshotContext(id: snap.id, createdAt: snap.createdAt)
                    await refreshSnapshots()
                } else {
                    snapshotFailed = true
                }
            } else {
                snapshotFailed = true
            }
        }

        // Sample data was loaded or left meanwhile; this script isn't for it.
        guard session == sessionGeneration else { return }

        let generator = ScriptGenerator()
        let script = generator.generate(packages: packagesToRemove, snapshot: snapshotCtx, strategy: strategy)
        let restoreScript = ReinstallScriptGenerator().generate(removing: packagesToRemove, cleanup: script)
        cleanupResult = CleanupResult(
            script: script,
            restoreScript: restoreScript,
            snapshotTaken: snapshotCtx != nil,
            snapshotFailed: snapshotFailed
        )
    }

    private func replaceSnapshotSummaries(with summaries: [SnapshotSummary]) {
        snapshots = summaries
        let retainedIDs = Set(summaries.map(\.id))
        if let loadedID = loadedSnapshot?.id, !retainedIDs.contains(loadedID) {
            loadedSnapshot = nil
        }
        if let requestedID = snapshotLoadRequestID, !retainedIDs.contains(requestedID) {
            snapshotLoadRequestID = nil
        }
    }

    private func replaceDemoSnapshots(with fullSnapshots: [Snapshot]) {
        loadedSnapshot = nil
        snapshotLoadRequestID = nil
        demoSnapshotDataByID = [:]
        snapshots = []

        for snapshot in fullSnapshots {
            guard let data = try? JSONEncoder().encode(snapshot) else { continue }
            demoSnapshotDataByID[snapshot.id] = data
            snapshots.append(SnapshotSummary(snapshot: snapshot))
        }
    }

    @discardableResult
    private func insertDemoSnapshot(_ snapshot: Snapshot) -> Bool {
        guard let data = try? JSONEncoder().encode(snapshot) else {
            actionError = "Couldn't keep the demo snapshot in memory."
            return false
        }
        demoSnapshotDataByID[snapshot.id] = data
        snapshots.insert(SnapshotSummary(snapshot: snapshot), at: 0)
        actionError = nil
        return true
    }

    // MARK: - Provenance actions

    /// Presents an `NSOpenPanel` pre-navigated to the user's home directory so
    /// the user can grant Installory read access to their shell history and agent
    /// session logs. The resulting security-scoped bookmark is stored in
    /// `FolderAccessManager` and persisted to UserDefaults.
    ///
    /// The open panel title and surrounding Settings UI copy explicitly name what
    /// will be read: `~/.zsh_history`, `~/.bash_history`,
    /// `~/.local/share/fish/fish_history`, `~/.claude/projects/`,
    /// `~/.codex/sessions/`, `~/.codex/archived_sessions/`, and `~/.local/share/opencode/opencode.db`.
    func requestProvenanceAccess() async {
        _ = await requestFolder(UserHome.directory)
    }

    /// Removes exactly the narrowest grant that covers the home directory.
    /// Other ancestor, descendant, and unrelated grants remain intact.
    ///
    /// Safe to call outside of an active scan (the Revoke button is shown only
    /// when the toggle is ON and the toggle is disabled while scanning).
    func revokeProvenanceAccess() {
        let homePath = UserHome.directory.path
        guard let storedPath = folderAccess.grantedPath(covering: homePath) else { return }
        stopInstallHistoryCollection()
        removeFolderAccess(path: storedPath)
    }

    /// True while install history is saved on disk, even when tracing is off, so
    /// Settings can always offer to erase it.
    private(set) var hasStoredInstallHistory = false

    /// Looks on disk whether there is saved install history to erase.
    func checkStoredInstallHistory() async {
        guard !isDemoMode, let persistence = provenancePersistence else {
            hasStoredInstallHistory = false
            return
        }
        let session = sessionGeneration
        // When the check fails, offer the button: a failed erase says so.
        let isStored = (try? await persistence.hasStoredHistory()) ?? true
        guard session == sessionGeneration else { return }
        hasStoredInstallHistory = isStored
    }

    /// Deletes all rows from `provenance_evidence` and clears the in-memory cache.
    /// Called when the user turns off provenance collection and confirms they want
    /// to erase stored install history.
    func clearProvenanceEvidence() async {
        // Stop a running collection first so it cannot write evidence or file
        // cache entries back after they are erased.
        stopInstallHistoryCollection()
        await cancelInstallHistoryCollection()
        guard let persistence = provenancePersistence else {
            actionError = "Couldn't erase install history because the local cache isn't available."
            return
        }
        do {
            try await persistence.deleteAll()
            provenanceByPackageId = [:]
            installHistoryReadAt = nil
            hasStoredInstallHistory = false
            actionError = nil
        } catch {
            actionError = "Couldn't erase install history. Your saved evidence is still on disk. \(error.localizedDescription)"
        }
    }

    // MARK: - Private

    private func restoreUIPreferences() {
        if let raw = UserDefaults.standard.string(forKey: DefaultsKey.sortOrder),
           let sort = PackageSortOrder(rawValue: raw) {
            sortOrder = sort
        }
        let presentation = InventoryPresentationPreferences.restore(
            from: UserDefaults.standard,
            viewModeKey: DefaultsKey.inventoryViewMode,
            tableSortOrderKey: DefaultsKey.tableSortOrder
        )
        inventoryViewMode = presentation.viewMode
        tableSortOrder = presentation.tableSortOrder
        if let raw = UserDefaults.standard.string(forKey: DefaultsKey.sidebarSelection),
           let sel = SidebarSelection(userDefaultsKey: raw) {
            sidebarSelection = sel
        }
    }

    private func restoreSettings() {
        if let raw = UserDefaults.standard.string(forKey: DefaultsKey.snapshotBeforeRemoval),
           let pref = SnapshotPreference(rawValue: raw) {
            snapshotBeforeRemoval = pref
        }
        if let raw = UserDefaults.standard.string(forKey: DefaultsKey.removalStrategy),
           let strategy = RemovalStrategy(rawValue: raw) {
            removalStrategy = strategy
        }
        // Bool defaults are `false` in UserDefaults when not yet set.
        // Guard with object(forKey:) for settings whose product default differs
        // from the raw UserDefaults default.
        if UserDefaults.standard.object(forKey: DefaultsKey.scanOnLaunch) != nil {
            scanOnLaunch = UserDefaults.standard.bool(forKey: DefaultsKey.scanOnLaunch)
        }
        if UserDefaults.standard.object(forKey: DefaultsKey.provenanceCollection) != nil {
            provenanceCollection = UserDefaults.standard.bool(forKey: DefaultsKey.provenanceCollection)
        }
    }

    private func loadDescriptionStoreInBackground() {
        guard let url = Bundle.main.url(forResource: "descriptions", withExtension: "json") else { return }
        Task { [weak self] in
            let store = await Task.detached(priority: .utility) {
                try? DescriptionStore(contentsOf: url)
            }.value
            guard let store else { return }
            self?.descriptionStore = store
        }
    }

    private var isAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    // MARK: - Scan

    /// - Parameter userInitiated: true for scans the user started (⌘R, Check
    ///   Again, a new folder grant). Only those may ask for a rating; the
    ///   automatic launch scan never does.
    func scan(userInitiated: Bool = false) async {
        guard !isDemoMode else { return }
        guard !isScanning else {
            // The user allowed a folder that the running scan can't see.
            if userInitiated { rescanRequested = true }
            return
        }
        let session = sessionGeneration
        isScanning = true
        defer {
            // After sample data was loaded or left, these describe another scan.
            if session == sessionGeneration {
                isScanning = false
                inFlightManagers = []
            }
        }
        repeat {
            rescanRequested = false
            await performScanPass(session: session)
            guard !Task.isCancelled, session == sessionGeneration else { return }
            // During the first-run guide more folders may still be allowed, so
            // `completeOnboarding()` takes this snapshot instead.
            if onboardingCompleted, !rescanRequested {
                await captureAutomaticFirstScanSnapshotIfNeeded()
                guard !Task.isCancelled, session == sessionGeneration else { return }
            }
        } while rescanRequested

        // After the AI setup audit, so the checkup that gates the review
        // request reflects this scan's findings rather than the previous one.
        if userInitiated {
            requestReviewIfAppropriate()
        }

        // MARK: Provenance collection (gated by user opt-in)
        //
        // Starts after packageDAO.replaceAll in the scan pass, so the FK constraint
        // (provenance_evidence.package_id → packages.id) is satisfied. It runs
        // as its own task so scan results show while session logs are read.
        startInstallHistoryCollection()
    }

    private func makeScanners(grantedURLs: [URL]) -> [any PackageScanner] {
        if let scannerFactory { return scannerFactory(grantedURLs) }
        let managerEnvironment = PackageManagerEnvironment.current
        let homeDirectory = UserHome.directory
        let pythonDiscovery = PythonInterpreterDiscovery(
            homeDirectory: homeDirectory,
            environment: managerEnvironment,
            projectVenvRoots: grantedURLs
        )
        return [
            BrewScanner(),
            PipScanner(discovery: pythonDiscovery),
            PipxScanner(),
            UvToolScanner(
                homeDirectory: homeDirectory,
                environment: managerEnvironment
            ),
            NpmScanner(),
            CargoScanner(),
            GemScanner(),
            MasScanner(applicationDirectories: grantedApplicationsDirectories(grantedURLs)),
            AgentSkillScanner(
                homeDirectory: homeDirectory,
                environment: managerEnvironment,
                grantedURLs: grantedURLs
            ),
            AgentCliScanner(
                homeDirectory: homeDirectory,
                environment: managerEnvironment,
                grantedURLs: grantedURLs
            ),
            EditorExtensionScanner(
                homeDirectory: homeDirectory,
                environment: managerEnvironment,
                grantedURLs: grantedURLs
            ),
        ]
    }

    /// One pass over every scanner, the projects and the AI setup, with the
    /// folders allowed right now. Publishes and saves nothing once `session`
    /// is over.
    private func performScanPass(session: Int) async {
        let scanStartedAt = Date()
        // The previous scan's install-history pass must not write evidence for
        // an inventory this scan is about to replace.
        await cancelInstallHistoryCollection()
        await retryInventoryLoadIfNeeded(session: session)
        guard !Task.isCancelled, session == sessionGeneration else { return }

        var accessedURLs: [URL] = []
        for (_, data) in folderAccess.grantedBookmarks() {
            if let url = folderAccess.startAccessing(data) {
                accessedURLs.append(url)
            }
        }
        defer {
            for url in accessedURLs { folderAccess.stopAccessing(url) }
        }

        let scanners = makeScanners(grantedURLs: accessedURLs)
        let scanCoordinator = ScanCoordinator(scanners: scanners, lastKnown: packages)
        let managedManagersByScanner = Dictionary(
            uniqueKeysWithValues: scanners.map { ($0.manager, $0.managedPackageManagers) }
        )

        // Double-buffer from the last-known inventory. Each successful scanner
        // replaces only the partitions it authoritatively observed; failures,
        // skips, and timeouts preserve those partitions instead of reporting
        // false removals or cascading away provenance.
        var buildPackages = packages
        var buildStatuses: [PackageManager: ScannerStatus] = [:]
        inFlightManagers = []

        for await event in await scanCoordinator.scan() {
            // Leaving the loop also stops the scanners that are still running.
            guard session == sessionGeneration else { return }
            switch event {
            case let .scannerStarted(manager):
                inFlightManagers.insert(manager)
            case let .scannerFinished(manager, status, pkgs):
                inFlightManagers.remove(manager)
                let managedManagers = managedManagersByScanner[manager] ?? [manager]
                for managedManager in managedManagers {
                    buildStatuses[managedManager] = partitionStatus(
                        status,
                        for: managedManager,
                        packages: pkgs
                    )
                }
                buildPackages = ScanInventoryReconciler.reconcile(
                    existing: buildPackages,
                    scanned: pkgs,
                    managedManagers: managedManagers,
                    status: status
                )
            case let .allFinished(perManager, _):
                inFlightManagers = []
                // `scannerFinished` carries the packages needed for partition
                // reconciliation. Re-read final statuses defensively without
                // replacing inventory with the success-only aggregate.
                for (manager, status) in perManager {
                    let managedManagers = managedManagersByScanner[manager] ?? [manager]
                    for managedManager in managedManagers {
                        // The matching `scannerFinished` event already recorded
                        // per-partition success counts. Only fill a missing status
                        // here; failure/timeout/skipped values carry no count split.
                        if buildStatuses[managedManager] == nil {
                            buildStatuses[managedManager] = status
                        }
                    }
                }
            }
        }

        // AsyncStream termination cancels the producer. Do not publish or
        // persist its incomplete double buffer when this consumer was cancelled.
        guard !Task.isCancelled, session == sessionGeneration else { return }

        // Swap in the freshly built results once. This is the only point
        // where `packages` and `scanStatuses` change during a scan.
        packages = buildPackages
        scanStatuses = buildStatuses
        reconcileInventorySelections()
        inFlightManagers = []
        lastScanCompletedAt = Date()

        if let dao = packageDAO {
            let persistedPackages = packages
            do {
                try await Task.detached(priority: .utility) {
                    try dao.replaceAll(with: persistedPackages)
                }.value
                storageWarning = nil
            } catch {
                storageWarning = "Couldn't save the latest scan to the local cache, so it won't be remembered next launch."
            }
            guard session == sessionGeneration else { return }
        }

        if let dao = scanRunDAO {
            let scanRun = ScanRun(
                id: UUID(),
                startedAt: scanStartedAt,
                completedAt: lastScanCompletedAt,
                perManagerResults: scanStatuses
            )
            do {
                try await Task.detached(priority: .utility) {
                    try dao.save(scanRun)
                }.value
            } catch {
                storageWarning = "Couldn't save scan history to the local cache."
            }
        }
        // Another pass follows at once; it looks at projects and AI setup.
        guard !rescanRequested, session == sessionGeneration else { return }

        // MARK: Project workspace discovery (granted project directories)
        //
        // Runs on a background executor using the same security-scoped URLs the
        // main scan loop started above (accessedURLs is still in scope here).
        // Read-only; results are in-memory only and are never persisted.
        if !accessedURLs.isEmpty {
            let scanner = ProjectWorkspaceScanner(grantedURLs: accessedURLs)
            do {
                let workspaces = try await Task.detached(priority: .utility) {
                    try await scanner.scan()
                }.value
                guard session == sessionGeneration else { return }
                projectWorkspaces = workspaces
            } catch {
                guard session == sessionGeneration else { return }
                projectWorkspaces = []
            }
        } else {
            projectWorkspaces = []
        }

        // MARK: AI setup audit (home folder grant required)
        guard !Task.isCancelled else { return }
        await runAgentConfigAudit(grantedURLs: accessedURLs)
    }

    /// Reads the saved inventory again if that failed at launch. Without it, a
    /// scan would start from nothing and delete the saved rows, and the install
    /// history, of every manager it couldn't read this time.
    private func retryInventoryLoadIfNeeded(session: Int) async {
        guard inventoryLoadFailed, packages.isEmpty, let dao = packageDAO else { return }
        let loaded = try? await Task.detached(priority: .utility) {
            try dao.loadAll()
        }.value
        guard session == sessionGeneration, let loaded else { return }
        inventoryLoadFailed = false
        packages = loaded
    }

    // MARK: - Install history (provenance)

    /// Starts collecting install history for the current inventory.
    ///
    /// Critical: the `provenanceCollection` guard is the primary enforcement of
    /// "provenance defaults OFF". Nothing outside this path calls the collectors.
    private func startInstallHistoryCollection() {
        guard provenanceCollection, !isDemoMode else { return }
        installHistoryTask?.cancel()
        installHistoryGeneration &+= 1
        let generation = installHistoryGeneration
        let cacheGate = database.map {
            GatedProvenanceFileCacheStore(base: ProvenanceFileCacheDAO(database: $0))
        }
        installHistoryCacheGate = cacheGate
        isCollectingInstallHistory = true
        installHistoryTask = Task { [weak self] in
            await self?.collectInstallHistory(cacheGate: cacheGate)
            guard let self, self.installHistoryGeneration == generation else { return }
            self.isCollectingInstallHistory = false
            self.installHistoryTask = nil
        }
    }

    /// Turning install history off: blocks further cache writes immediately
    /// (synchronously, before this returns) and cancels the running task.
    private func stopInstallHistoryCollection() {
        installHistoryCacheGate?.close()
        installHistoryTask?.cancel()
    }

    /// Cancels any running install-history collection and waits until it has
    /// stopped, so nothing it would write can land after the caller proceeds.
    func cancelInstallHistoryCollection() async {
        // Turning history off and on again while this waits starts another
        // collection, which has to stop too.
        while let task = installHistoryTask {
            let generation = installHistoryGeneration
            task.cancel()
            await task.value
            if generation == installHistoryGeneration {
                installHistoryTask = nil
                isCollectingInstallHistory = false
            }
        }
    }

    private func collectInstallHistory(cacheGate: GatedProvenanceFileCacheStore?) async {
        guard provenanceCollection, !Task.isCancelled else { return }

        // Require a security-scoped bookmark covering the home directory.
        // The user grants this via "Grant read access…" in Settings → Privacy.
        let homeDir = UserHome.directory
        guard
            let homePath = folderAccess.grantedPath(covering: homeDir.path),
            let homeBookmarkPair = folderAccess.grantedBookmarks().first(where: { $0.path == homePath })
        else { return }

        // Start security-scoped access for the home directory grant.
        // `startAccessingSecurityScopedResource` is reference-counted, so this
        // is independent of any access a scan started.
        guard let homeURL = folderAccess.startAccessing(homeBookmarkPair.bookmark) else { return }
        defer { folderAccess.stopAccessing(homeURL) }

        // Run collectors on a background executor. File I/O must stay off the
        // main actor. All captured values are Sendable. Session-log collectors
        // walk newest first within byte/time budgets and reuse the per-file
        // cache, so unchanged logs are not re-read on every scan.
        let capturedPackages = packages
        let capturedHomeURL = homeURL
        let fileCache: (any ProvenanceFileCacheStore)? = cacheGate
        let collection = Task.detached(priority: .utility) {
            ProvenanceCollector(
                shellCollector: ShellHistoryCollector(homeDirectory: capturedHomeURL),
                claudeCodeCollector: ClaudeCodeLogCollector(
                    homeDirectory: capturedHomeURL,
                    cache: fileCache
                ),
                codexCollector: CodexLogCollector(
                    homeDirectory: capturedHomeURL,
                    cache: fileCache
                ),
                opencodeCollector: OpenCodeLogCollector(
                    databasePath: capturedHomeURL
                        .appendingPathComponent(".local/share/opencode/opencode.db")
                )
            ).collectWithOutcome(packages: capturedPackages)
        }
        // A detached task does not inherit cancellation; forward it so the
        // collectors stop promptly when a new scan or Clear History arrives.
        let outcome = await withTaskCancellationHandler {
            await collection.value
        } onCancel: {
            collection.cancel()
        }

        // A cancelled collection returns no (or partial) evidence; never let it
        // replace what is shown or stored.
        guard !Task.isCancelled, provenanceCollection else { return }

        // Persist evidence and refresh the in-memory cache. packageDAO.replaceAll
        // already ran in scan(), so FK constraints are satisfied.
        // Finding nothing doesn't erase an earlier answer: old logs get deleted
        // and a run can stop early. Only better evidence, a reinstall or the
        // same log read in full replaces it. Packages that are gone are dropped.
        let evidenceList = outcome.merged(with: provenanceByPackageId)
        let byId = Dictionary(
            evidenceList.map { ($0.packageId, $0) },
            uniquingKeysWith: { _, newest in newest }
        )
        provenanceByPackageId = byId
        installHistoryReadAt = Date()
        if let persistence = provenancePersistence {
            do {
                try await persistence.upsertAll(evidenceList)
            } catch {
                storageWarning = "Couldn't save the latest install history to the local cache, so it won't be remembered next launch."
            }
        }
    }

    /// Reads AI tool settings (MCP servers, instruction files, permissions)
    /// off the main actor. Requires a grant covering the home folder; access to
    /// that bookmark is started for the duration, as provenance does.
    private func runAgentConfigAudit(grantedURLs: [URL]) async {
        let session = sessionGeneration
        let homeDirectory = UserHome.directory
        guard
            let homePath = folderAccess.grantedPath(covering: homeDirectory.path),
            let homeBookmarkPair = folderAccess.grantedBookmarks().first(where: { $0.path == homePath }),
            let homeURL = folderAccess.startAccessing(homeBookmarkPair.bookmark)
        else {
            agentConfigAudit = nil
            agentConfigAuditedAt = nil
            return
        }
        defer { folderAccess.stopAccessing(homeURL) }

        let projectRoots = AISetupPresentation.projectRoots(
            workspaces: projectWorkspaces.map(\.path),
            grantedFolders: grantedURLs,
            homeDirectory: homeDirectory
        )
        let visibleRoots = grantedURLs + [homeURL]
        let audit = await Task.detached(priority: .utility) {
            // Default binary search directories; findings about programs in
            // folders the sandbox can't see are softened afterwards.
            let raw = AgentConfigAuditor(
                homeDirectory: homeDirectory,
                projectRoots: projectRoots
            ).audit()
            return AISetupSandboxAdjustment.adjust(
                raw,
                visibleRoots: visibleRoots,
                homeDirectory: homeDirectory
            )
        }.value
        guard !Task.isCancelled, session == sessionGeneration else { return }
        let knownPrograms = programsInUse
        agentConfigAudit = audit
        agentConfigAuditedAt = Date()
        // Something that looked unused a moment ago may turn out to run an MCP
        // server or a hook, so go over what is ticked and shown again.
        if programsInUse != knownPrograms { reconcileInventorySelections() }
    }

    private func partitionStatus(
        _ status: ScannerStatus,
        for manager: PackageManager,
        packages: [Package]
    ) -> ScannerStatus {
        guard case .succeeded(_, let durationMs) = status else { return status }
        return .succeeded(
            count: packages.lazy.filter { $0.manager == manager }.count,
            durationMs: durationMs
        )
    }

    private func scanner(for manager: PackageManager, grantedURLs: [URL]) -> (any PackageScanner)? {
        let environment = PackageManagerEnvironment.current
        let homeDirectory = UserHome.directory
        switch manager {
        case .brew, .brewCask: return BrewScanner()
        case .pip:
            return PipScanner(discovery: PythonInterpreterDiscovery(
                homeDirectory: homeDirectory,
                environment: environment,
                projectVenvRoots: grantedURLs
            ))
        case .pipx:            return PipxScanner()
        case .uv:
            return UvToolScanner(
                homeDirectory: homeDirectory,
                environment: environment
            )
        case .npm:             return NpmScanner()
        case .cargo:           return CargoScanner()
        case .gem:             return GemScanner()
        case .mas:             return MasScanner(applicationDirectories: grantedApplicationsDirectories(grantedURLs))
        case .agentSkill:
            return AgentSkillScanner(
                homeDirectory: homeDirectory,
                environment: environment,
                grantedURLs: grantedURLs
            )
        case .agentCli:
            return AgentCliScanner(
                homeDirectory: homeDirectory,
                environment: environment,
                grantedURLs: grantedURLs
            )
        case .editorExtension:
            return EditorExtensionScanner(
                homeDirectory: homeDirectory,
                environment: environment,
                grantedURLs: grantedURLs
            )
        }
    }

    private func grantedApplicationsDirectories(_ grantedRoots: [URL]) -> [URL] {
        let homeApplications = UserHome.directory
            .appendingPathComponent("Applications", isDirectory: true)
        let candidates = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeApplications,
        ]

        return candidates.filter { candidate in
            grantedRoots.contains { root in
                let rootPath = root.standardizedFileURL.path
                let candidatePath = candidate.standardizedFileURL.path
                return rootPath == candidatePath || candidatePath.hasPrefix(rootPath + "/")
            }
        }
    }
}
