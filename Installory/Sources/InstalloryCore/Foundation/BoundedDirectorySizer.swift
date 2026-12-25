import Foundation

struct DirectorySizeLimits: Sendable, Equatable {
    let maxEntriesPerMeasurement: Int
    let maxBytesPerMeasurement: Int64
    let maxDurationPerMeasurement: Duration
    let maxEntriesPerScan: Int
    let maxBytesPerScan: Int64
    let maxDurationPerScan: Duration

    static let `default` = DirectorySizeLimits(
        maxEntriesPerMeasurement: 100_000,
        maxBytesPerMeasurement: 128 * 1_024 * 1_024 * 1_024,
        maxDurationPerMeasurement: .seconds(1),
        maxEntriesPerScan: 500_000,
        maxBytesPerScan: 512 * 1_024 * 1_024 * 1_024,
        maxDurationPerScan: .seconds(3)
    )
}

enum DirectorySizeIncompleteReason: Sendable, Equatable {
    case entryLimit
    case byteLimit
    case timeLimit
    case scanEntryLimit
    case scanByteLimit
    case scanTimeLimit
    case unreadable
    case unsafeRoot
}

enum DirectorySizeResult: Sendable, Equatable {
    case complete(Int64)
    case incomplete(DirectorySizeIncompleteReason)

    var sizeBytes: Int64? {
        guard case .complete(let size) = self else { return nil }
        return size
    }
}

enum SizeRoot: Sendable, Equatable {
    case tree(URL)
    case file(URL)

    fileprivate var url: URL {
        switch self {
        case .tree(let url), .file(let url): url
        }
    }
}

/// Measures logical bytes without following symlinks or publishing partial sums.
/// A fresh mutable value is created inside each scanner invocation so budget state
/// never crosses tasks or actor boundaries.
struct BoundedDirectorySizer {
    private struct PendingItem {
        let url: URL
        let rootKind: SizeRoot?
    }

    private let directoryAccess: any DirectoryAccessProvider
    private let limits: DirectorySizeLimits
    private let skipping: @Sendable (URL) -> Bool
    private let clock: ContinuousClock
    private let scanStartedAt: ContinuousClock.Instant
    private var scanEntries = 0
    private var scanBytes: Int64 = 0

    /// - Parameter skipping: folders and files inside a measured tree that are
    ///   never looked at. Their bytes are left out of the total.
    init(
        directoryAccess: any DirectoryAccessProvider,
        limits: DirectorySizeLimits = .default,
        skipping: @escaping @Sendable (URL) -> Bool = { _ in false }
    ) {
        self.directoryAccess = directoryAccess
        self.limits = limits
        self.skipping = skipping
        let clock = ContinuousClock()
        self.clock = clock
        self.scanStartedAt = clock.now
    }

    /// True once this scan's share of time or files is used up, so every
    /// further measurement would come back empty. Callers can then skip the
    /// work that only prepares one.
    var isSpent: Bool {
        scanEntries >= limits.maxEntriesPerScan || isOutOfTime
    }

    private var isOutOfTime: Bool {
        scanStartedAt.duration(to: clock.now) >= limits.maxDurationPerScan
    }

    mutating func measure(
        _ roots: [SizeRoot],
        constrainedTo allowedRoot: URL? = nil
    ) async throws -> DirectorySizeResult {
        try Task.checkCancellation()
        if let allowedRoot {
            let resolvedBoundary = directoryAccess
                .resolvingSymlinks(at: allowedRoot.standardizedFileURL)
                .standardizedFileURL
            var resolvedFolders: [String: URL] = [:]
            for root in roots {
                try Task.checkCancellation()
                let resolvedRoot = resolvedLocation(of: root, folders: &resolvedFolders)
                guard Self.isContained(resolvedRoot, in: resolvedBoundary) else {
                    return .incomplete(.unsafeRoot)
                }
                // Following links costs time too, and a Python package can
                // list tens of thousands of files.
                if isOutOfTime { return .incomplete(.scanTimeLimit) }
            }
        }
        let measurementStartedAt = clock.now
        var measurementEntries = 0
        var measurementBytes: Int64 = 0
        var seenPaths: Set<String> = []
        var pending = roots
            .sorted { $0.url.standardizedFileURL.path > $1.url.standardizedFileURL.path }
            .map { PendingItem(url: $0.url, rootKind: $0) }

        while let item = pending.popLast() {
            if let reason = try await checkpoint(
                measurementStartedAt: measurementStartedAt,
                measurementEntries: measurementEntries
            ) {
                return .incomplete(reason)
            }

            let url = item.url.standardizedFileURL
            guard seenPaths.insert(url.path).inserted else { continue }

            measurementEntries += 1
            scanEntries += 1
            if measurementEntries > limits.maxEntriesPerMeasurement {
                return .incomplete(.entryLimit)
            }
            if scanEntries > limits.maxEntriesPerScan {
                return .incomplete(.scanEntryLimit)
            }

            let metadata: FileSystemItemMetadata
            do {
                metadata = try directoryAccess.metadata(at: url)
            } catch where isMissingItem(error) {
                // A listed file can be gone by the time it's measured (a tool
                // that is running rewrites its own files). It takes no space.
                // A tree whose top folder is missing has no known size.
                if case .tree = item.rootKind { return .incomplete(.unreadable) }
                continue
            } catch {
                return .incomplete(.unreadable)
            }

            if let reason = try await checkpoint(
                measurementStartedAt: measurementStartedAt,
                measurementEntries: measurementEntries
            ) {
                return .incomplete(reason)
            }

            switch metadata.kind {
            case .regularFile:
                if case .tree = item.rootKind {
                    return .incomplete(.unsafeRoot)
                }
                guard let size = metadata.logicalSizeBytes, size >= 0,
                      let nextMeasurement = addingWithoutOverflow(measurementBytes, size),
                      let nextScan = addingWithoutOverflow(scanBytes, size) else {
                    return .incomplete(.byteLimit)
                }
                if nextMeasurement > limits.maxBytesPerMeasurement {
                    return .incomplete(.byteLimit)
                }
                if nextScan > limits.maxBytesPerScan {
                    return .incomplete(.scanByteLimit)
                }
                measurementBytes = nextMeasurement
                scanBytes = nextScan

            case .directory:
                if case .file = item.rootKind {
                    return .incomplete(.unsafeRoot)
                }
                let children: [URL]
                do {
                    children = try directoryAccess.contentsOfDirectory(at: url)
                } catch where item.rootKind == nil && isMissingItem(error) {
                    continue
                } catch {
                    return .incomplete(.unreadable)
                }
                if let reason = try await checkpoint(
                    measurementStartedAt: measurementStartedAt,
                    measurementEntries: measurementEntries
                ) {
                    return .incomplete(reason)
                }
                pending.append(contentsOf: children
                    .filter { !skipping($0) }
                    .sorted { $0.standardizedFileURL.path > $1.standardizedFileURL.path }
                    .map { PendingItem(url: $0, rootKind: nil) })

            case .symbolicLink:
                if item.rootKind != nil {
                    return .incomplete(.unsafeRoot)
                }

            case .other:
                if item.rootKind != nil {
                    return .incomplete(.unsafeRoot)
                }
            }
        }

        return .complete(measurementBytes)
    }

    private func checkpoint(
        measurementStartedAt: ContinuousClock.Instant,
        measurementEntries: Int
    ) async throws -> DirectorySizeIncompleteReason? {
        try Task.checkCancellation()
        if measurementStartedAt.duration(to: clock.now) >= limits.maxDurationPerMeasurement {
            return .timeLimit
        }
        if isOutOfTime { return .scanTimeLimit }
        if measurementEntries.isMultiple(of: 32) {
            await Task.yield()
            try Task.checkCancellation()
        }
        return nil
    }

    /// Where `root` really is. A listed file that is itself a link is refused
    /// when it's measured, so only the folders above it matter here, and a
    /// package's files share a few of those.
    private func resolvedLocation(of root: SizeRoot, folders: inout [String: URL]) -> URL {
        let url = root.url.standardizedFileURL
        guard case .file = root else {
            return directoryAccess.resolvingSymlinks(at: url).standardizedFileURL
        }
        let folder = url.deletingLastPathComponent()
        let resolved = folders[folder.path] ?? directoryAccess.resolvingSymlinks(at: folder)
        folders[folder.path] = resolved
        return resolved.appendingPathComponent(url.lastPathComponent).standardizedFileURL
    }

    private func addingWithoutOverflow(_ lhs: Int64, _ rhs: Int64) -> Int64? {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : sum
    }

    private static func isContained(_ candidate: URL, in root: URL) -> Bool {
        let rootComponents = root.standardizedFileURL.pathComponents
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        return candidateComponents.count >= rootComponents.count
            && candidateComponents.prefix(rootComponents.count).elementsEqual(rootComponents)
    }
}
