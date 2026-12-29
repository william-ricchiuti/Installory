import InstalloryCore
import StoreKit
import SwiftUI

/// Why a dedicated analysis view has no rows to display.
///
/// A positive "no findings" message is reserved for a completed scan in which
/// no manager failed, timed out or was blocked from its folder. Managers that
/// simply aren't installed don't make results inconclusive; saved inventory
/// with unknown coverage, failed or timed-out scans, and tools whose folders
/// aren't granted yet do.
enum AnalysisEmptyState: Equatable {
    case scanInProgress
    case noInventory
    case incompleteCoverage
    /// Incomplete coverage caused only by tools whose folders aren't granted.
    case foldersNotGranted
    case noResults

    static func resolve(
        packageCount: Int,
        isScanning: Bool,
        isDemoMode: Bool,
        scanStatuses: [PackageManager: ScannerStatus]
    ) -> AnalysisEmptyState {
        if isScanning {
            return .scanInProgress
        }
        if isDemoMode {
            return packageCount == 0 ? .noInventory : .noResults
        }

        // A scanner that failed or timed out makes results inconclusive, and
        // so does one the sandbox kept out of an ungranted folder (the tool is
        // there, Installory just couldn't read it). Any other `.skipped` means
        // the manager isn't present on this Mac, which is a complete answer.
        let hasScanProblem = scanStatuses.values.contains { status in
            switch status {
            case .failed, .timedOut: true
            case .succeeded, .skipped: false
            }
        }
        if hasScanProblem {
            return .incompleteCoverage
        }
        if scanStatuses.values.contains(where: \.isAccessNeeded) {
            return .foldersNotGranted
        }
        if packageCount == 0 {
            return .noInventory
        }
        // Saved inventory with no scan this session has unknown coverage.
        return scanStatuses.isEmpty ? .incompleteCoverage : .noResults
    }
}

/// Sections that can contain shell-removable packages and expose bulk controls.
extension SidebarSelection {
    var supportsCleanupControls: Bool {
        switch self {
        case .all, .manager, .duplicates, .orphans, .skills:
            return true
        case .dashboard, .aiSetup, .readOnly, .diskUsage, .aiInstalled, .projects, .snapshot:
            return false
        }
    }
}

struct AnalysisEmptyStateView: View {
    let state: AnalysisEmptyState
    let noResultsTitle: String
    let noResultsSystemImage: String
    let noResultsDescription: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(description)
        }
    }

    private var title: String {
        switch state {
        case .scanInProgress: "Analysis in Progress"
        case .noInventory: "No Package Inventory"
        case .incompleteCoverage, .foldersNotGranted: "Results May Be Incomplete"
        case .noResults: noResultsTitle
        }
    }

    private var systemImage: String {
        switch state {
        case .scanInProgress: "arrow.triangle.2.circlepath"
        case .noInventory: "shippingbox"
        case .incompleteCoverage: "exclamationmark.triangle"
        case .foldersNotGranted: "folder.badge.questionmark"
        case .noResults: noResultsSystemImage
        }
    }

    private var description: String {
        switch state {
        case .scanInProgress:
            "Installory is still scanning. This analysis will update when the scan finishes."
        case .noInventory:
            "Grant access to a package directory and run a scan before using this analysis."
        case .incompleteCoverage:
            "A package manager scan failed or timed out, or this saved inventory hasn\u{2019}t been rescanned yet. Review Scan Coverage and scan again before relying on this analysis."
        case .foldersNotGranted:
            "Some tools\u{2019} folders aren\u{2019}t granted yet, so Installory couldn\u{2019}t look inside them. Use Add Folder in the sidebar to allow access, then scan again."
        case .noResults:
            noResultsDescription
        }
    }
}

/// How a sidebar destination uses the window.
enum DestinationLayout: Equatable {
    /// Sidebar + list column + package detail column.
    case listWithDetail
    /// Sidebar + one full-width view; there is no package selection to detail.
    case fullWidth
}

extension SidebarSelection {
    /// Destinations without a package selection that drives the detail column
    /// render full width instead of leaving an empty "No Package Selected" pane.
    var destinationLayout: DestinationLayout {
        switch self {
        case .dashboard, .aiSetup, .projects, .snapshot:
            return .fullWidth
        case .all, .manager, .readOnly, .duplicates, .orphans, .diskUsage, .aiInstalled, .skills:
            return .listWithDetail
        }
    }
}

struct RootView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @State private var showingBaselineCompare = false
    /// Shared by both split-view layouts so a collapsed sidebar stays collapsed
    /// when switching between full-width and list destinations.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @Environment(\.requestReview) private var requestReview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var layout: DestinationLayout {
        (coordinator.sidebarSelection ?? .all).destinationLayout
    }

    var body: some View {
        @Bindable var coordinator = coordinator

        Group {
            switch layout {
            case .fullWidth:
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    SidebarView()
                } detail: {
                    fullWidthDestination
                }
            case .listWithDetail:
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    SidebarView()
                } content: {
                    listDestination
                        .navigationSplitViewColumnWidth(min: 300, ideal: 360)
                } detail: {
                    packageDetail
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Menu {
                    DirectoryGrantsView()
                    Divider()
                    Button("Grant Custom Directory\u{2026}", systemImage: "folder") {
                        Task { await coordinator.grantCustomDirectory() }
                    }
                } label: {
                    Label("Grant Access", systemImage: "folder.badge.plus")
                }
                .help("Grant Installory read access to a folder")
            }

            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 8) {
                    if coordinator.isScanning {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Button {
                        coordinator.isCleanupMode.toggle()
                        if !coordinator.isCleanupMode {
                            coordinator.selectedForCleanup = []
                        }
                    } label: {
                        Label(
                            coordinator.isCleanupMode ? "Exit Cleanup Mode" : "Cleanup Mode",
                            systemImage: coordinator.isCleanupMode ? "checklist.checked" : "checklist"
                        )
                    }
                    .disabled(
                        !coordinator.canEnterCleanupMode
                    )
                    .help(
                        coordinator.canEnterCleanupMode
                            ? "Select packages to generate a cleanup script (⇧⌘K)"
                            : "No packages in this section have a generated removal command"
                    )

                    Button {
                        Task { await coordinator.captureManualSnapshot() }
                    } label: {
                        Label("Snapshot Now", systemImage: "camera.viewfinder")
                    }
                    .help("Capture a manual snapshot of the current inventory")
                    .disabled(coordinator.packages.isEmpty || coordinator.isScanning)

                    Menu {
                        Button("Save This Setup\u{2026}", systemImage: "square.and.arrow.down") {
                            Task { await coordinator.saveSetup() }
                        }
                        .disabled(coordinator.packages.isEmpty || coordinator.isScanning)
                        Button("Import Saved Setup\u{2026}", systemImage: "arrow.down.doc") {
                            Task {
                                if await coordinator.pickBaselineFile() {
                                    showingBaselineCompare = true
                                }
                            }
                        }
                        .disabled(coordinator.packages.isEmpty)
                        if coordinator.baselinePayload != nil {
                            Button("Compare with Saved Setup\u{2026}", systemImage: "arrow.triangle.2.circlepath") {
                                showingBaselineCompare = true
                            }
                            Divider()
                            Button("Clear Saved Setup", systemImage: "trash", role: .destructive) {
                                coordinator.clearBaseline()
                            }
                        }
                    } label: {
                        Label("Saved Setup", systemImage: coordinator.baselinePayload != nil ? "checklist" : "doc.badge.arrow.up")
                    }
                    .help("Compare this Mac against a setup saved on another Mac")

                    Button {
                        Task { await coordinator.refresh() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(coordinator.isScanning)
                    .keyboardShortcut("r", modifiers: .command)
                    .help("Rescan all granted directories (⌘R)")
                }
            }
        }
        .frame(minWidth: 900, minHeight: 580)
        .overlay(alignment: .bottom) {
            if let notice = coordinator.clipboardNotice {
                ClipboardNoticeView(message: notice)
                    .padding(.bottom, 24)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .smooth, value: coordinator.clipboardNotice)
        .task {
            coordinator.recordLaunchDay()
            await coordinator.hydratePersistedState()
            await coordinator.autoScanIfNeeded()
        }
        // The coordinator decides (ReviewPromptPolicy); the view only asks.
        .onChange(of: coordinator.reviewRequestToken) { _, _ in
            guard coordinator.onboardingCompleted, !coordinator.isDemoMode else { return }
            requestReview()
        }
        // Persisted here rather than in PackageListView, which unmounts whenever the
        // user navigates to one of the dedicated sections above.
        .onChange(of: coordinator.sidebarSelection) { _, _ in
            coordinator.reconcileCleanupSelectionForCurrentSidebar()
            coordinator.reconcileSelectedPackageForCurrentSidebar()
            coordinator.persistUIPreferences()
        }
        .onChange(of: coordinator.isCleanupMode) { _, _ in
            // Also catches the global keyboard command in a section without a
            // package that can produce a removal command.
            coordinator.reconcileCleanupSelectionForCurrentSidebar()
        }
        // One sheet for the whole removal flow: the snapshot question, then the
        // script, swapped in place. Two sibling sheets dropped the script when
        // "Skip Snapshot" dismissed one and presented the other in one update.
        .sheet(isPresented: Binding(
            get: { coordinator.isRemovalSheetPresented },
            set: { if !$0 { coordinator.dismissRemovalSheet() } }
        )) {
            Group {
                if let result = coordinator.cleanupResult {
                    CleanupScriptSheetView(result: result)
                } else if let packages = coordinator.pendingRemovalPackages {
                    SnapshotChoiceSheet(packages: packages)
                }
            }
            .environment(coordinator)
        }
        .sheet(isPresented: Binding(
            get: { !coordinator.onboardingCompleted },
            set: { _ in }
        )) {
            OnboardingView()
                .environment(coordinator)
        }
        .sheet(isPresented: $showingBaselineCompare) {
            BaselineCompareView()
                .environment(coordinator)
        }
        // A window can't show an alert over its own sheet, so the guide and the
        // comparison show errors themselves while they are open.
        .actionErrorAlert(
            coordinator: coordinator,
            isActive: coordinator.onboardingCompleted && !showingBaselineCompare
        )
    }

    // MARK: - Destinations

    @ViewBuilder
    private var fullWidthDestination: some View {
        switch coordinator.sidebarSelection {
        case .snapshot(let id):
            SnapshotContentView(snapshotID: id)
                // New identity per snapshot so its @State (loading, filters) resets.
                .id(id)
        case .projects:
            ProjectsView()
        case .aiSetup:
            AISetupView()
        default:
            DashboardView()
        }
    }

    @ViewBuilder
    private var listDestination: some View {
        switch coordinator.sidebarSelection {
        case .duplicates:
            DuplicatesView()
        case .orphans:
            OrphansView()
        case .diskUsage:
            DiskUsageView()
        case .aiInstalled:
            AIInstalledView()
        case .skills:
            SkillsView()
        default:
            PackageListView()
        }
    }

    @ViewBuilder
    private var packageDetail: some View {
        if let pkg = coordinator.selectedPackage {
            PackageDetailView(package: pkg)
                // Fresh per-package @State (e.g. the note draft).
                .id(pkg.id)
        } else {
            ContentUnavailableView {
                Label("No Package Selected", systemImage: "shippingbox")
            } description: {
                Text("Select a package from the list to view its details.")
            }
        }
    }

}

/// Transient "Copied …" confirmation for menu commands that copy text.
private struct ClipboardNoticeView: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "checkmark.circle.fill")
            .font(.callout.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(Color.primary.opacity(0.08)) }
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .accessibilityAddTraits(.isStaticText)
            .onAppear {
                AccessibilityNotification.Announcement(message).post()
            }
    }
}

extension View {
    /// Surfaces a failed user-initiated action (export, manual snapshot) as an alert.
    /// Applied wherever those actions can be triggered — the main window and Settings.
    func actionErrorAlert(coordinator: AppCoordinator, isActive: Bool = true) -> some View {
        alert(
            "Something didn\u{2019}t work",
            isPresented: Binding(
                get: { isActive && coordinator.actionError != nil },
                set: { if !$0 { coordinator.dismissActionError() } }
            )
        ) {
            Button("OK", role: .cancel) { coordinator.dismissActionError() }
        } message: {
            if let message = coordinator.actionError {
                Text(message)
            }
        }
    }
}

#Preview {
    RootView()
        .environment(AppCoordinator())
}
