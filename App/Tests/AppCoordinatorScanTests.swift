import Foundation
import InstalloryCore
import Testing
@testable import Installory

/// Holds a scan open until the test lets it finish, and counts the scans.
private actor ScanGate {
    private var started = 0
    private var isOpen = false
    private var startWaiters: [(count: Int, waiter: CheckedContinuation<Void, Never>)] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    /// Called by the scanner. Waits until `open()` was called.
    func enter() async {
        started += 1
        let ready = startWaiters.filter { $0.count <= started }
        startWaiters.removeAll { $0.count <= started }
        for entry in ready { entry.waiter.resume() }
        if !isOpen {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
    }

    func waitUntilStarted(_ count: Int = 1) async {
        guard started < count else { return }
        await withCheckedContinuation { startWaiters.append((count: count, waiter: $0)) }
    }

    func open() {
        isOpen = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }

    var startCount: Int { started }
}

@MainActor
private final class PassCounter {
    var count = 0
}

/// Suites run at the same time but share one UserDefaults. A test that changes
/// the "first snapshot taken" flag holds this, so another can't change it halfway.
@MainActor
enum FirstSnapshotFlagLock {
    private static var isHeld = false

    static func acquire() async {
        while isHeld { await Task.yield() }
        isHeld = true
    }

    static func release() { isHeld = false }
}

private struct FakeScanner: PackageScanner {
    let manager: PackageManager
    let managedPackageManagers: Set<PackageManager>
    let unavailableReason = "not here"
    let result: @Sendable () async throws -> [Package]

    init(
        manager: PackageManager = .brew,
        result: @escaping @Sendable () async throws -> [Package]
    ) {
        self.manager = manager
        self.managedPackageManagers = [manager]
        self.result = result
    }

    func isAvailable() async -> Bool { true }
    func scan() async throws -> [Package] { try await result() }
}

private struct UserStateTestError: Error, Sendable {}

/// Stands in for the saved pins, notes and hidden packages.
private actor UserStateStore {
    private(set) var rows: [String: PackageUserState]
    private var readFails: Bool

    init(rows: [PackageUserState] = [], readFails: Bool = false) {
        self.rows = Dictionary(rows.map { ($0.packageId, $0) }, uniquingKeysWith: { _, new in new })
        self.readFails = readFails
    }

    func setReadFails(_ fails: Bool) { readFails = fails }

    func fetchAll() throws -> [PackageUserState] {
        if readFails { throw UserStateTestError() }
        return Array(rows.values)
    }

    func upsert(_ state: PackageUserState) { rows[state.packageId] = state }

    func note(for id: String) -> String? { rows[id]?.note }

    nonisolated var client: PackageUserStatePersistenceClient {
        PackageUserStatePersistenceClient(
            fetchAll: { try await self.fetchAll() },
            upsert: { await self.upsert($0) }
        )
    }
}

@Suite("AppCoordinator scans, sample data and annotations", .serialized)
@MainActor
struct AppCoordinatorScanTests {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstalloryScanTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func package(
        _ name: String,
        manager: PackageManager = .brew,
        sizeBytes: Int64? = 512,
        dependencies: [String] = []
    ) -> Package {
        Package(
            id: "\(manager.rawValue)::\(name)",
            manager: manager,
            qualifier: nil,
            name: name,
            version: "1.0",
            installPath: URL(fileURLWithPath: "/opt/homebrew/Cellar/\(name)/1.0"),
            installedAt: Date(timeIntervalSince1970: 1_600_000_000),
            installedAtConfidence: .high,
            sizeBytes: sizeBytes,
            isExplicit: true,
            isReadOnly: false,
            dependencies: dependencies,
            lastSeen: Date(timeIntervalSince1970: 1_720_100_000)
        )
    }

    private func savedState(_ id: String, note: String?) -> PackageUserState {
        PackageUserState(packageId: id, note: note, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// Lets queued saves reach the store.
    private func waitForNote(_ note: String?, id: String, in store: UserStateStore) async -> Bool {
        for _ in 0..<200 {
            if await store.note(for: id) == note { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    // MARK: What Home and Settings say

    @Test("A tool whose scan failed is named as not checked on Home")
    func failedScanIsACoverageGap() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            scannersOverride: { _ in [FakeScanner { throw UserStateTestError() }] }
        )
        await coordinator.hydratePersistedState()
        await coordinator.scan()
        #expect(coordinator.checkupInput(pathComponents: []).coverageGaps.contains(.other("Homebrew")))

        coordinator.enterDemoMode()
        #expect(coordinator.checkupInput(pathComponents: []).coverageGaps.isEmpty)
    }

    @Test("Saved install history can be erased even when tracing is off")
    func storedHistoryIsNoticedAndErased() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let rows = PassCounter()
        rows.count = 1
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            provenancePersistenceOverride: ProvenancePersistenceClient(
                fetchAll: { [] },
                upsertAll: { _ in },
                deleteAll: { await MainActor.run { rows.count = 0 } },
                hasStoredHistory: { await MainActor.run { rows.count > 0 } }
            )
        )
        await coordinator.hydratePersistedState()
        #expect(!coordinator.hasStoredInstallHistory)
        await coordinator.checkStoredInstallHistory()
        #expect(coordinator.hasStoredInstallHistory)

        await coordinator.clearProvenanceEvidence()
        #expect(!coordinator.hasStoredInstallHistory)
        await coordinator.checkStoredInstallHistory()
        #expect(!coordinator.hasStoredInstallHistory)
    }

    // MARK: Folder allowed during a scan

    @Test("A folder allowed while a scan is running is scanned before that scan ends")
    func grantDuringScanGoesRoundAgain() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = ScanGate()
        let before = package("ripgrep")
        let after = package("wget")
        let passes = PassCounter()
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            scannersOverride: { _ in
                passes.count += 1
                // The second pass stands for the scan that can see the new folder.
                let found = passes.count == 1 ? [before] : [before, after]
                return [FakeScanner { await gate.enter(); return found }]
            }
        )
        await coordinator.hydratePersistedState()

        let scan = Task { await coordinator.scan(userInitiated: true) }
        await gate.waitUntilStarted()
        // What allowing a folder does while the first scan is still running.
        await coordinator.scan(userInitiated: true)
        #expect(coordinator.isScanning)
        await gate.open()
        await scan.value

        #expect(passes.count == 2)
        #expect(Set(coordinator.packages.map(\.id)) == [before.id, after.id])
        #expect(!coordinator.isScanning)
    }

    @Test("The automatic launch scan doesn't make a running scan repeat")
    func automaticOverlapDoesNotRepeat() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = ScanGate()
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            scannersOverride: { _ in [FakeScanner { await gate.enter(); return [] }] }
        )
        await coordinator.hydratePersistedState()

        let scan = Task { await coordinator.scan() }
        await gate.waitUntilStarted()
        await coordinator.scan()
        await gate.open()
        await scan.value

        #expect(await gate.startCount == 1)
    }

    @Test("The first snapshot waits until the guide is finished and all folders are in")
    func firstSnapshotWaitsForTheGuide() async throws {
        await FirstSnapshotFlagLock.acquire()
        defer { FirstSnapshotFlagLock.release() }
        let defaults = UserDefaults.standard
        let keys = ["app.installory.firstScanSnapshotTaken", "app.installory.onboarding.completed"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defaults.removeObject(forKey: keys[0])
        defer {
            for (key, value) in zip(keys, previous) {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let found = package("wget")
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            scannersOverride: { _ in [FakeScanner { [found] }] }
        )
        coordinator.onboardingCompleted = false
        await coordinator.hydratePersistedState()

        await coordinator.scan(userInitiated: true)
        await coordinator.refreshSnapshots()
        #expect(coordinator.snapshots.isEmpty)

        coordinator.completeOnboarding()
        for _ in 0..<200 where coordinator.snapshots.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.snapshots.map(\.reason) == [.autoFirstScan])
    }

    // MARK: Sample data stays apart

    @Test("A scan that sample data interrupted runs again after leaving it")
    func interruptedScanRunsAfterSampleData() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = ScanGate()
        let found = package("found")
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            scannersOverride: { _ in [FakeScanner { await gate.enter(); return [found] }] }
        )
        coordinator.scanOnLaunch = false
        await coordinator.hydratePersistedState()
        let scan = Task { await coordinator.scan(userInitiated: true) }
        await gate.waitUntilStarted()
        coordinator.enterDemoMode()
        coordinator.exitDemoMode()
        await gate.waitUntilStarted(2)
        await gate.open()
        await scan.value
        for _ in 0..<200 where coordinator.isScanning || coordinator.packages.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(coordinator.packages.map(\.id) == [found.id])
        #expect(!coordinator.isScanning)
    }

    @Test("A scan that ends after sample data was loaded changes nothing on screen or on disk")
    func sampleDataIsNotReplacedByARunningScan() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try Database(directory: directory)
        let stored = package("stored")
        try PackageDAO(database: database).replaceAll(with: [stored])
        let gate = ScanGate()
        let found = package("found")
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            scannersOverride: { _ in [FakeScanner { await gate.enter(); return [found] }] }
        )
        await coordinator.hydratePersistedState()

        let scan = Task { await coordinator.scan(userInitiated: true) }
        await gate.waitUntilStarted()
        coordinator.enterDemoMode()
        #expect(!coordinator.isScanning)
        let sample = Set(coordinator.packages.map(\.id))
        await gate.open()
        await scan.value

        #expect(coordinator.isDemoMode)
        #expect(Set(coordinator.packages.map(\.id)) == sample)
        #expect(coordinator.scanStatuses.isEmpty)
        #expect(try PackageDAO(database: database).loadAll().map(\.id) == [stored.id])
    }

    @Test("Refresh in sample data keeps the section, search and selection")
    func refreshInSampleDataStaysPut() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AppCoordinator(dataDirectoryOverride: directory)
        coordinator.enterDemoMode()
        coordinator.sidebarSelection = .aiSetup
        coordinator.searchQuery = "node"
        await coordinator.captureManualSnapshot()
        let snapshots = coordinator.snapshots.count

        await coordinator.refresh()

        #expect(coordinator.isDemoMode)
        #expect(coordinator.sidebarSelection == .aiSetup)
        #expect(coordinator.searchQuery == "node")
        #expect(coordinator.snapshots.count == snapshots)
    }

    @Test("Notes, pins and hidden packages are not shared between sample data and the real Mac")
    func sampleAnnotationsStayInMemory() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = "brew::ffmpeg"
        let store = UserStateStore(rows: [savedState(id, note: "real note")])
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            packageUserStatePersistenceOverride: store.client,
            scannersOverride: { _ in [] }
        )
        coordinator.scanOnLaunch = false
        await coordinator.hydratePersistedState()
        #expect(coordinator.note(for: id) == "real note")

        coordinator.enterDemoMode()
        #expect(coordinator.note(for: id) == nil)
        #expect(coordinator.projectWorkspaces.isEmpty)
        coordinator.toggleHidden(id)
        coordinator.setNote("sample note", for: id)
        #expect(coordinator.note(for: id) == "sample note")

        coordinator.exitDemoMode()
        await coordinator.hydratePersistedState()

        #expect(coordinator.note(for: id) == "real note")
        #expect(!coordinator.isHidden(id))
        #expect(await store.note(for: id) == "real note")
    }

    @Test("A note draft goes to the side it was typed on when sample data is loaded or left")
    func closingNoteDraftKeepsItsSide() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ffmpeg = package("ffmpeg")
        let store = UserStateStore(rows: [savedState(ffmpeg.id, note: "old")])
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            packageUserStatePersistenceOverride: store.client,
            scannersOverride: { _ in [] }
        )
        coordinator.scanOnLaunch = false
        await coordinator.hydratePersistedState()

        // The detail view hands in its draft just after sample data replaced it.
        coordinator.selectedPackage = ffmpeg
        coordinator.enterDemoMode()
        #expect(coordinator.saveNoteDraftIfChanged("real draft", for: ffmpeg.id))
        #expect(coordinator.note(for: ffmpeg.id) == nil)
        #expect(await waitForNote("real draft", id: ffmpeg.id, in: store))

        coordinator.selectedPackage = ffmpeg
        coordinator.setNote("sample note", for: ffmpeg.id)
        coordinator.exitDemoMode()
        #expect(!coordinator.saveNoteDraftIfChanged("sample draft", for: ffmpeg.id))
        await coordinator.hydratePersistedState()
        #expect(coordinator.note(for: ffmpeg.id) == "real draft")
        #expect(await store.note(for: ffmpeg.id) == "real draft")
    }

    @Test("Remember my choice in sample data doesn't change the setting for real removals")
    func sampleRemovalChoiceIsNotRemembered() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AppCoordinator(dataDirectoryOverride: directory)
        coordinator.snapshotBeforeRemoval = .ask
        coordinator.enterDemoMode()
        let sample = try #require(coordinator.packages.first { $0.isRemovalScriptEligible })

        await coordinator.confirmRemoval(packages: [sample], takeSnapshot: false, remember: true)

        #expect(coordinator.cleanupResult != nil)
        #expect(coordinator.snapshotBeforeRemoval == .ask)
    }

    // MARK: Annotations are never erased

    @Test("A pin doesn't erase the stored note when the saved notes couldn't be read")
    func failedAnnotationLoadBlocksEdits() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ffmpeg = package("ffmpeg")
        let database = try Database(directory: directory)
        try PackageDAO(database: database).replaceAll(with: [ffmpeg])
        let store = UserStateStore(
            rows: [savedState(ffmpeg.id, note: "keep: used by backup job")],
            readFails: true
        )
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            packageUserStatePersistenceOverride: store.client,
            scannersOverride: { _ in [FakeScanner { [ffmpeg] }] }
        )
        await coordinator.hydratePersistedState()
        #expect(coordinator.packages.map(\.id) == [ffmpeg.id])

        coordinator.togglePinned(ffmpeg.id)
        #expect(!coordinator.isPinned(ffmpeg.id))
        #expect(coordinator.actionError != nil)
        #expect(await store.note(for: ffmpeg.id) == "keep: used by backup job")

        // Refresh reads them again, and pinning then keeps the note.
        await store.setReadFails(false)
        coordinator.dismissActionError()
        await coordinator.refresh()
        #expect(coordinator.note(for: ffmpeg.id) == "keep: used by backup job")
        coordinator.togglePinned(ffmpeg.id)
        #expect(coordinator.isPinned(ffmpeg.id))
        #expect(coordinator.actionError == nil)
        #expect(await waitForNote("keep: used by backup job", id: ffmpeg.id, in: store))
    }

    @Test("An open note field picks up a note that could only be read later")
    func openNoteFieldFollowsTheSavedNote() {
        func draft(_ draft: String, from old: String, to new: String) -> String {
            AppCoordinator.noteDraft(draft, savedNoteChangedFrom: old, to: new)
        }
        // Untouched: closing the field must not write its old, empty text.
        #expect(draft("", from: "", to: "keep") == "keep")
        // Typed meanwhile: neither text is lost.
        #expect(draft("mine", from: "", to: "keep") == "keep\nmine")
        // Save Note itself, and edits to a note that was already there.
        #expect(draft("mine", from: "", to: "mine") == "mine")
        #expect(draft("mine 2", from: "mine", to: "mine 1") == "mine 2")
        #expect(draft("mine", from: "keep", to: "") == "mine")
    }

    @Test("An empty list is only called empty once the saved results are open")
    func savedResultsAreOpenedFirst() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AppCoordinator(dataDirectoryOverride: directory)
        #expect(coordinator.isOpeningSavedResults)
        coordinator.enterDemoMode()
        #expect(!coordinator.isOpeningSavedResults)
        coordinator.exitDemoMode()
        await coordinator.hydratePersistedState()
        #expect(!coordinator.isOpeningSavedResults)
    }

    @Test("Quick changes are saved in order")
    func annotationSavesKeepTheirOrder() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UserStateStore()
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            packageUserStatePersistenceOverride: store.client
        )
        await coordinator.hydratePersistedState()
        for number in 1...50 {
            coordinator.setNote("note \(number)", for: "brew::ffmpeg")
        }
        #expect(await waitForNote("note 50", id: "brew::ffmpeg", in: store))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await store.note(for: "brew::ffmpeg") == "note 50")
    }

    // MARK: Cleanup selection

    @Test("Review and free up clears the search and drops rows that stop being safe")
    func preselectionFollowsTheLatestScan() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try Database(directory: directory)
        let library = package("tinylib", sizeBytes: 9_000)
        let tool = package("tinytool", sizeBytes: 8_000)
        try PackageDAO(database: database).replaceAll(with: [library, tool])
        let dependent = package("bigapp", sizeBytes: nil, dependencies: ["tinylib"])
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            scannersOverride: { _ in [FakeScanner { [library, tool, dependent] }] }
        )
        await coordinator.hydratePersistedState()
        coordinator.searchQuery = "something else"

        coordinator.reviewAndFreeUpSpace()

        #expect(coordinator.searchQuery.isEmpty)
        #expect(coordinator.isCleanupMode)
        #expect(coordinator.selectedForCleanup == [library.id, tool.id])
        let visible = Set(coordinator.filteredPackageSource.map(\.id))
        #expect(coordinator.selectedForCleanup.isSubset(of: visible))

        await coordinator.scan()

        #expect(coordinator.selectedForCleanup == [tool.id])
        #expect(coordinator.cleanupSelectionNotice?.contains("tinylib") == true)
    }

    @Test("A row the user ticked again stays ticked after a scan")
    func userChoiceSurvivesAScan() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try Database(directory: directory)
        let library = package("tinylib", sizeBytes: 9_000)
        try PackageDAO(database: database).replaceAll(with: [library])
        let dependent = package("bigapp", sizeBytes: nil, dependencies: ["tinylib"])
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            scannersOverride: { _ in [FakeScanner { [library, dependent] }] }
        )
        await coordinator.hydratePersistedState()
        coordinator.reviewAndFreeUpSpace()
        coordinator.selectedForCleanup.remove(library.id)
        coordinator.selectedForCleanup.insert(library.id)

        await coordinator.scan()

        #expect(coordinator.selectedForCleanup == [library.id])
        #expect(coordinator.cleanupSelectionNotice == nil)
    }

    @Test("Hiding a package unticks it, and a search still finds it")
    func hiddenPackagesCanBeFoundAgain() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try Database(directory: directory)
        let aom = package("aom")
        try PackageDAO(database: database).replaceAll(with: [aom, package("wget")])
        let coordinator = AppCoordinator(dataDirectoryOverride: directory)
        await coordinator.hydratePersistedState()
        coordinator.sidebarSelection = .all
        coordinator.searchQuery = ""
        coordinator.selectedForCleanup = [aom.id]

        coordinator.toggleHidden(aom.id)

        #expect(coordinator.selectedForCleanup.isEmpty)
        #expect(!coordinator.filteredPackageSource.contains { $0.id == aom.id })
        coordinator.searchQuery = "aom"
        #expect(coordinator.filteredPackageSource.map(\.id) == [aom.id])
    }

    @Test("A second press while a script is being prepared does nothing")
    func secondPressIsIgnored() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = ScanGate()
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory,
            snapshotCaptureOverride: { _, _, _ in
                await gate.enter()
                throw UserStateTestError()
            }
        )
        let wget = package("wget")
        let first = Task {
            await coordinator.generateAndShowCleanupScript(packages: [wget], captureSnapshot: true)
        }
        await gate.waitUntilStarted()
        #expect(coordinator.isPreparingRemovalScript)
        await coordinator.generateAndShowCleanupScript(packages: [wget], captureSnapshot: true)
        await gate.open()
        await first.value

        #expect(await gate.startCount == 1)
        #expect(coordinator.cleanupResult != nil)
        #expect(!coordinator.isPreparingRemovalScript)
    }

    // MARK: Saved setup

    @Test("An inventory exported as JSON can be imported as a saved setup; other JSON is refused")
    func savedSetupImport() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let wget = package("wget")
        let coordinator = AppCoordinator(
            dataDirectoryOverride: directory.appendingPathComponent("data", isDirectory: true),
            scannersOverride: { _ in [FakeScanner { [wget] }] }
        )
        await coordinator.hydratePersistedState()
        await coordinator.scan()

        let export = directory.appendingPathComponent("inventory.json")
        try InventoryExporter().export([wget], format: .json)
            .write(to: export, atomically: true, encoding: .utf8)
        try await coordinator.importBaseline(from: export)
        #expect(coordinator.baselineChangeSet?.added.isEmpty == true)
        #expect(coordinator.baselineChangeSet?.removed.isEmpty == true)

        let other = directory.appendingPathComponent("package.json")
        try #"{"name": "something", "version": "1.0.0"}"#
            .write(to: other, atomically: true, encoding: .utf8)
        await #expect(throws: SetupFileError.self) {
            try await coordinator.importBaseline(from: other)
        }
    }

    // MARK: Folder paths

    @Test("A path no allowed folder covers isn't reported as gone")
    func uncoveredPathIsNotMissing() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = AppCoordinator(dataDirectoryOverride: directory)
        let path = URL(fileURLWithPath: "/installory-test-\(UUID().uuidString)/tool")
        #expect(coordinator.packageInstallPathStatus(at: path) == .notAllowed)
    }
}
