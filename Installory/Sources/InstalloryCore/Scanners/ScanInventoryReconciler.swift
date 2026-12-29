import Foundation

/// Merges one scanner result into the last known inventory without converting
/// a failed, skipped, or timed-out scan into false package removals.
public enum ScanInventoryReconciler {
    /// Replaces the scanner's managed partitions after a successful scan, or
    /// after a skipped one that established the tool is really gone.
    ///
    /// A successful empty result authoritatively clears those partitions. So
    /// does `ScanCoordinator.noLongerInstalledReason`: the coordinator looked
    /// where the last-known packages were, could read those places, and found
    /// them empty. Every other non-success status preserves the last-known
    /// packages until a later scan can observe the filesystem successfully.
    public static func reconcile(
        existing: [Package],
        scanned: [Package],
        managedManagers: Set<PackageManager>,
        status: ScannerStatus
    ) -> [Package] {
        switch status {
        case .succeeded:
            break
        case .skipped(let reason) where reason == ScanCoordinator.noLongerInstalledReason:
            break
        case .skipped, .failed, .timedOut:
            return existing
        }

        let preserved = existing.filter { !managedManagers.contains($0.manager) }
        let replacements = scanned.filter { managedManagers.contains($0.manager) }
        return preserved + replacements
    }
}

/// Works out what became of a package that an earlier scan found and this one
/// didn't, by looking at the place it was installed.
///
/// Folder listings are remembered for the life of the value, so use a fresh
/// one for each scanner result.
struct LastKnownPackageCheck {
    enum Outcome: Sendable, Equatable {
        /// The place is readable and the package isn't there.
        case gone
        /// The place is readable and something is still there.
        case present
        /// The place can't be read right now, so nothing can be concluded.
        case unknown
    }

    private enum Listing {
        case names(Set<String>)
        case missing
        case unreadable
    }

    private let directoryAccess: any DirectoryAccessProvider
    private var listings: [String: Listing] = [:]

    init(directoryAccess: any DirectoryAccessProvider) {
        self.directoryAccess = directoryAccess
    }

    mutating func outcome(for package: Package) -> Outcome {
        if let installPath = package.installPath { return outcome(at: installPath) }
        if let qualifier = package.qualifier, qualifier.hasPrefix("/") {
            return outcome(at: URL(fileURLWithPath: qualifier))
        }
        return .unknown
    }

    /// Walks up from `url` to the nearest folder that can be listed.
    private mutating func outcome(at url: URL) -> Outcome {
        var item = url.standardizedFileURL
        while item.pathComponents.count > 1 {
            let parent = item.deletingLastPathComponent().standardizedFileURL
            switch listing(of: parent) {
            case .names(let names):
                if names.contains(item.lastPathComponent) {
                    return item == url.standardizedFileURL ? .present : .unknown
                }
                // A disk that isn't plugged in is not an uninstall.
                return parent.path == "/Volumes" ? .unknown : .gone
            case .unreadable:
                return .unknown
            case .missing:
                item = parent
            }
        }
        return .unknown
    }

    private mutating func listing(of folder: URL) -> Listing {
        if let known = listings[folder.path] { return known }
        let result: Listing
        do {
            result = .names(Set(
                try directoryAccess.contentsOfDirectory(at: folder).map(\.lastPathComponent)
            ))
        } catch where isMissingItem(error) {
            result = .missing
        } catch {
            result = .unreadable
        }
        listings[folder.path] = result
        return result
    }
}
