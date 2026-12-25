import Foundation

/// Events emitted by `ScanCoordinator.scan()`.
public enum ScanEvent: Sendable {
    case scannerStarted(PackageManager)
    case scannerFinished(PackageManager, ScannerStatus, [Package])
    case allFinished(perManager: [PackageManager: ScannerStatus], allPackages: [Package])
}

/// Runs all registered `PackageScanner`s concurrently and streams `ScanEvent`s
/// as each scanner starts, finishes, and when all are done.
///
/// This actor has no UI isolation. `AppCoordinator` consumes its event stream on
/// the main actor and projects scan state into SwiftUI.
public actor ScanCoordinator {
    private let scanners: [any PackageScanner]
    private let timeouts: [PackageManager: TimeInterval]
    private let lastKnown: [Package]
    private let directoryAccess: any DirectoryAccessProvider

    // npm is given the highest budget because deep nvm trees with many node
    // versions each carrying a large global node_modules can take noticeably
    // longer than the other scanners' filesystem walks. So can pip, which reads
    // every project's virtual environment.
    private static let defaultTimeouts: [PackageManager: TimeInterval] = [
        .brew: 5, .brewCask: 5, .pip: 30, .npm: 30,
        .pipx: 5, .uv: 8, .cargo: 5, .gem: 5, .mas: 5,
    ]

    /// - Parameters:
    ///   - lastKnown: the inventory from the previous scan. With it, a package
    ///     missing from a new result is dropped only when the place it was
    ///     installed could be read. Packages in a folder that refused access
    ///     are kept, and packages of a tool that was removed altogether are
    ///     cleared instead of staying forever.
    ///   - directoryAccess: used only to look at those places.
    public init(
        scanners: [any PackageScanner],
        timeouts: [PackageManager: TimeInterval] = [:],
        lastKnown: [Package] = [],
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider()
    ) {
        self.scanners = scanners
        self.lastKnown = lastKnown
        self.directoryAccess = directoryAccess
        self.timeouts = Self.defaultTimeouts.merging(timeouts) { _, override in override }
    }

    /// Runs every scanner concurrently and yields events as they happen.
    /// The stream completes after `.allFinished` is yielded.
    public func scan() -> AsyncStream<ScanEvent> {
        let scanners = self.scanners
        let timeouts = self.timeouts
        let lastKnown = self.lastKnown
        let directoryAccess = self.directoryAccess
        return AsyncStream { (continuation: AsyncStream<ScanEvent>.Continuation) in
            let producer = Task.detached {
                var allPackages: [Package] = []
                var perManager: [PackageManager: ScannerStatus] = [:]

                await withTaskGroup(
                    of: (PackageManager, ScannerStatus, [Package])?.self
                ) { group in
                    for scanner in scanners {
                        let mgr = scanner.manager
                        let timeoutSecs = timeouts[mgr] ?? 30
                        let managed = scanner.managedPackageManagers
                        let previous = lastKnown.filter { managed.contains($0.manager) }

                        group.addTask {
                            guard !Task.isCancelled else { return nil }
                            // .scannerStarted must be yielded before awaiting scan().
                            continuation.yield(.scannerStarted(mgr))
                            let start = Date()
                            let status: ScannerStatus
                            var packages: [Package]
                            do {
                                let pkgs = try await withTimeout(timeoutSecs) {
                                    guard await scanner.isAvailable() else {
                                        throw ScannerUnavailable(reason: scanner.unavailableReason)
                                    }
                                    let found = ScanCoordinator.keepingKnownIDs(
                                        try await scanner.scan(), from: previous
                                    )
                                    return found + ScanCoordinator.packagesToKeep(
                                        from: previous,
                                        afterFinding: found,
                                        directoryAccess: directoryAccess
                                    )
                                }
                                let ms = Int(Date().timeIntervalSince(start) * 1000)
                                status = .succeeded(count: pkgs.count, durationMs: ms)
                                packages = pkgs
                            } catch let unavailable as ScannerUnavailable {
                                let remaining = try? await withTimeout(timeoutSecs) {
                                    ScanCoordinator.packagesRemainingAfterRemoval(
                                        from: previous,
                                        directoryAccess: directoryAccess
                                    )
                                }
                                if let remaining {
                                    status = .skipped(reason: ScanCoordinator.noLongerInstalledReason)
                                    packages = remaining
                                } else {
                                    status = .skipped(reason: unavailable.reason)
                                    packages = []
                                }
                            } catch is TimeoutError {
                                let ms = Int(Date().timeIntervalSince(start) * 1000)
                                status = .timedOut(durationMs: ms)
                                packages = []
                            } catch is CancellationError {
                                return nil
                            } catch where ScanCoordinator.isPermissionDenied(error) {
                                // The sandbox can see that a folder exists but not read it
                                // until the user grants access. That is "not granted yet",
                                // not a broken scan.
                                status = .skipped(reason: ScanCoordinator.accessNeededReason)
                                packages = []
                            } catch {
                                let ms = Int(Date().timeIntervalSince(start) * 1000)
                                status = .failed(reason: error.localizedDescription, durationMs: ms)
                                packages = []
                            }
                            guard !Task.isCancelled else { return nil }
                            continuation.yield(.scannerFinished(mgr, status, packages))
                            return (mgr, status, packages)
                        }
                    }

                    for await result in group {
                        guard let (mgr, status, pkgs) = result else { continue }
                        perManager[mgr] = status
                        allPackages += pkgs
                    }
                }

                guard !Task.isCancelled else {
                    continuation.finish()
                    return
                }
                continuation.yield(.allFinished(perManager: perManager, allPackages: allPackages))
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                producer.cancel()
            }
        }
    }
}

extension ScanCoordinator {
    /// Skip reason used when the sandbox refused to read a tool's folder
    /// because it hasn't been granted yet. The app matches on it to tell
    /// "not granted" apart from "not installed".
    public static let accessNeededReason = "Installory needs read access to this tool's folder"

    /// Skip reason used when a tool that an earlier scan found has been removed.
    /// The packages sent with it are the ones to keep; `ScanInventoryReconciler`
    /// clears the rest.
    public static let noLongerInstalledReason = "No longer on this Mac"

    /// How long a package stays listed while its place can't be looked at.
    nonisolated static let longestTimeUnseen: TimeInterval = 30 * 24 * 60 * 60

    /// Gives a package the id it had before when only the id's spelling changed.
    ///
    /// Notes, pins and install history are stored under the id. A pip id names
    /// the interpreter, and one interpreter has several names (`python3`,
    /// `python3.13`); an npm id used to hold the name inside `package.json`
    /// instead of the folder's. The package is recognized by where it is.
    nonisolated static func keepingKnownIDs(
        _ found: [Package],
        from previous: [Package]
    ) -> [Package] {
        func place(_ package: Package) -> String? {
            guard let path = package.installPath?.standardizedFileURL else { return nil }
            switch package.manager {
            case .npm:
                return path.path
            case .pip:
                // The folder name holds the version, so it changes with updates.
                return path.deletingLastPathComponent().path + "\n"
                    + PackageIdentity.normalizedName(package.name, manager: .pip)
            default:
                return nil
            }
        }
        var usedIDs = Set(found.map(\.id))
        let known = Set(previous.map(\.id))
        var formerIDs: [String: String] = [:]
        for package in previous where !usedIDs.contains(package.id) {
            if let place = place(package) { formerIDs[place] = package.id }
        }
        guard !formerIDs.isEmpty else { return found }
        return found.map { package in
            guard !known.contains(package.id), let place = place(package),
                  let id = formerIDs[place], usedIDs.insert(id).inserted else { return package }
            return package.withID(id)
        }
    }

    /// Last-known packages that a successful scan didn't find but can't rule
    /// out either, because the place they were installed couldn't be read.
    /// A package not seen for ``longestTimeUnseen`` is let go: its folder was
    /// most likely deleted, or its access removed for good.
    nonisolated static func packagesToKeep(
        from previous: [Package],
        afterFinding found: [Package],
        now: Date = Date(),
        directoryAccess: any DirectoryAccessProvider
    ) -> [Package] {
        let foundIDs = Set(found.map(\.id))
        var check = LastKnownPackageCheck(directoryAccess: directoryAccess)
        return previous.filter { package in
            guard !foundIDs.contains(package.id) else { return false }
            // Nothing says where it was, so a successful scan is the best answer.
            guard package.installPath != nil || package.qualifier?.hasPrefix("/") == true else {
                return false
            }
            guard now.timeIntervalSince(package.lastSeen) < longestTimeUnseen else { return false }
            return check.outcome(for: package) == .unknown
        }
    }

    /// The last-known packages that may still be there after a scanner reported
    /// its tool missing, or nil when none of them is known to be gone.
    nonisolated static func packagesRemainingAfterRemoval(
        from previous: [Package],
        directoryAccess: any DirectoryAccessProvider
    ) -> [Package]? {
        guard !previous.isEmpty else { return nil }
        var check = LastKnownPackageCheck(directoryAccess: directoryAccess)
        let remaining = previous.filter { check.outcome(for: $0) != .gone }
        return remaining.count < previous.count ? remaining : nil
    }

    /// True when `error`, or any error it wraps, is a file-permission refusal.
    nonisolated static func isPermissionDenied(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoPermissionError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == Int(EPERM) || nsError.code == Int(EACCES) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return isPermissionDenied(underlying)
        }
        return false
    }
}

private extension Package {
    func withID(_ id: String) -> Package {
        Package(
            id: id, manager: manager, qualifier: qualifier, name: name, version: version,
            installPath: installPath, installedAt: installedAt,
            installedAtConfidence: installedAtConfidence, sizeBytes: sizeBytes,
            isExplicit: isExplicit, isReadOnly: isReadOnly, dependencies: dependencies,
            artifactPaths: artifactPaths, lastSeen: lastSeen, summary: summary
        )
    }
}

private struct ScannerUnavailable: Error, Sendable {
    let reason: String
}
