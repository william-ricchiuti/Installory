import Foundation

/// Filters granted URLs down to existing directories, deduplicating by path.
struct ProjectWorkspaceDiscovery {
    static func roots(
        grantedURLs: [URL],
        directoryAccess: any DirectoryAccessProvider
    ) -> [URL] {
        var seen: Set<String> = []
        var roots: [URL] = []
        for granted in grantedURLs {
            let standardized = granted.standardizedFileURL
            guard seen.insert(standardized.path).inserted else { continue }
            guard directoryAccess.fileExists(at: standardized),
                  let metadata = try? directoryAccess.metadata(at: standardized),
                  metadata.kind == .directory else { continue }
            roots.append(standardized)
        }
        return roots.sorted { $0.path < $1.path }
    }
}

/// Discovers project workspaces under directories the user has granted
/// read access to.
///
/// A workspace is a directory (a granted root itself, or one of its direct
/// children) containing a recognizable marker file: `.git`, `package.json`,
/// `node_modules`, `pyproject.toml`, `requirements.txt`, `Pipfile`, `.venv`,
/// `Cargo.toml`, or a `*.xcodeproj` bundle. Only direct children of each root
/// are inspected, so the walk is shallow, bounded, and read-only. No process
/// is ever executed and nothing outside the granted roots is touched.
/// The home folder, and any folder above it, is never a project. Inside home,
/// personal folders (`PersonalFolders`) and hidden folders are never opened:
/// hidden folders there hold keys and sign-ins (`.ssh`, `.aws`) or tools
/// (`.nvm`, `.pyenv`), not projects. Homebrew's folders are never projects.
///
/// Workspaces are purely informational: the app never removes them.
public struct ProjectWorkspaceScanner: Sendable {
    public struct Limits: Sendable, Equatable {
        public let maximumRoots: Int
        public let maximumDirectoriesPerRoot: Int
        public let maximumWorkspaces: Int

        public init(
            maximumRoots: Int = 64,
            maximumDirectoriesPerRoot: Int = 5_000,
            maximumWorkspaces: Int = 500
        ) {
            self.maximumRoots = maximumRoots
            self.maximumDirectoriesPerRoot = maximumDirectoriesPerRoot
            self.maximumWorkspaces = maximumWorkspaces
        }

        public static let `default` = Limits()
    }

    private let roots: [URL]
    private let directoryAccess: any DirectoryAccessProvider
    private let limits: Limits
    private let directorySizeLimits: DirectorySizeLimits
    private let homeDirectory: URL
    /// The home folder as given and with any links in its path followed.
    private let homePaths: [[String]]

    /// Sizing budget for all project folders together. Project sizes are
    /// secondary information, so the whole project step gets at most 1.5 s of
    /// sizing (0.5 s per project); folders not measured in time show no size.
    /// Before 1.6.1 each project got its own 1 s budget, which made scans with
    /// many large projects take tens of seconds.
    static let defaultSizeLimits = DirectorySizeLimits(
        maxEntriesPerMeasurement: 100_000,
        maxBytesPerMeasurement: 128 * 1_024 * 1_024 * 1_024,
        maxDurationPerMeasurement: .milliseconds(500),
        maxEntriesPerScan: 500_000,
        maxBytesPerScan: 512 * 1_024 * 1_024 * 1_024,
        maxDurationPerScan: .milliseconds(1_500)
    )

    /// Discovers and uses every granted directory as a scan root.
    public init(
        grantedURLs: [URL],
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        limits: Limits = .default,
        homeDirectory: URL = UserHome.directory
    ) {
        self.init(
            roots: ProjectWorkspaceDiscovery.roots(
                grantedURLs: grantedURLs,
                directoryAccess: directoryAccess
            ),
            directoryAccess: directoryAccess,
            limits: limits,
            directorySizeLimits: Self.defaultSizeLimits,
            homeDirectory: homeDirectory
        )
    }

    /// Uses exactly the given roots (no discovery).
    public init(
        roots: [URL],
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        limits: Limits = .default,
        homeDirectory: URL = UserHome.directory
    ) {
        self.init(
            roots: roots,
            directoryAccess: directoryAccess,
            limits: limits,
            directorySizeLimits: Self.defaultSizeLimits,
            homeDirectory: homeDirectory
        )
    }

    init(
        roots: [URL],
        directoryAccess: any DirectoryAccessProvider,
        limits: Limits,
        directorySizeLimits: DirectorySizeLimits,
        homeDirectory: URL = UserHome.directory
    ) {
        self.roots = roots
        self.directoryAccess = directoryAccess
        self.limits = limits
        self.directorySizeLimits = directorySizeLimits
        let home = homeDirectory.standardizedFileURL
        self.homeDirectory = home
        self.homePaths = [
            home.pathComponents,
            directoryAccess.resolvingSymlinks(at: home).standardizedFileURL.pathComponents,
        ]
    }

    private enum HomeRelation {
        case home
        /// Home sits somewhere below this folder.
        case aboveHome
        /// A folder directly inside home.
        case insideHome
        case elsewhere
    }

    private func relationToHome(_ url: URL) -> HomeRelation {
        let spellings = [
            url.standardizedFileURL.pathComponents,
            directoryAccess.resolvingSymlinks(at: url).standardizedFileURL.pathComponents,
        ]
        var isInside = false
        for path in spellings {
            for home in homePaths {
                if path == home { return .home }
                if home.starts(with: path) { return .aboveHome }
                if path.count == home.count + 1, path.starts(with: home) { isInside = true }
            }
        }
        return isInside ? .insideHome : .elsewhere
    }

    public func scan() async throws -> [ProjectWorkspace] {
        try Task.checkCancellation()
        guard roots.count <= limits.maximumRoots else { return [] }

        var workspaces: [ProjectWorkspace] = []
        var seen: Set<String> = []
        // One budget for every project in this scan.
        var sizer = BoundedDirectorySizer(
            directoryAccess: directoryAccess,
            limits: directorySizeLimits,
            skipping: PersonalFolders.isSecretStore
        )

        for (rootIndex, root) in roots.enumerated() {
            try await checkpoint(rootIndex)
            // Homebrew's folders are a Git checkout, not a project of the user's.
            guard !PersonalFolders.isToolPrefix(root) else { continue }
            guard !PersonalFolders.isSecretStore(root) else { continue }
            // With a home-folder grant, home itself is never a project and its
            // personal folders (Documents, Desktop, Pictures, Library, …) and
            // hidden folders are never opened.
            let rootRelation = relationToHome(root)
            let isHome = rootRelation == .home
            // A tool's own folder that was granted for its packages, like ~/.nvm.
            if rootRelation == .insideHome, root.lastPathComponent.hasPrefix(".") { continue }
            // The folder home sits in (/Users) only holds people's home folders.
            if let home = homePaths.last, rootRelation == .aboveHome,
               directoryAccess.resolvingSymlinks(at: root).standardizedFileURL.pathComponents
                == Array(home.dropLast()) {
                continue
            }
            let rootChildren: [URL]
            do {
                rootChildren = try directoryAccess.contentsOfDirectory(at: root)
            } catch {
                continue
            }
            try Task.checkCancellation()
            guard rootChildren.count <= limits.maximumDirectoriesPerRoot else { continue }

            // The root itself may be a single project (the user granted it
            // directly); otherwise inspect each direct child directory.
            var candidates: [URL] = rootRelation == .home || rootRelation == .aboveHome ? [] : [root]
            for child in rootChildren.sorted(by: {
                $0.standardizedFileURL.path < $1.standardizedFileURL.path
            }) {
                let standardized = child.standardizedFileURL
                let name = standardized.lastPathComponent
                if isHome, name.hasPrefix(".") || PersonalFolders.isPersonalName(name) { continue }
                if PersonalFolders.isSecretStore(standardized) { continue }
                if rootRelation == .aboveHome {
                    switch relationToHome(standardized) {
                    case .home, .aboveHome: continue
                    case .insideHome, .elsewhere: break
                    }
                }
                guard let metadata = try? directoryAccess.metadata(at: standardized),
                      metadata.kind == .directory else { continue }
                candidates.append(standardized)
            }

            for (index, candidate) in candidates.enumerated() {
                try await checkpoint(index)
                guard seen.insert(candidate.path).inserted else { continue }
                guard workspaces.count < limits.maximumWorkspaces else {
                    return workspaces
                }
                guard let workspace = try await makeWorkspace(
                    at: candidate,
                    containedIn: root,
                    sizer: &sizer
                ) else { continue }
                workspaces.append(workspace)
            }
        }

        try Task.checkCancellation()
        return workspaces
    }

    private func makeWorkspace(
        at candidate: URL,
        containedIn root: URL,
        sizer: inout BoundedDirectorySizer
    ) async throws -> ProjectWorkspace? {
        try Task.checkCancellation()
        let resolved = directoryAccess
            .resolvingSymlinks(at: candidate)
            .standardizedFileURL
        // Compare like with like: the granted folder may itself be reached
        // through a link.
        let resolvedRoot = directoryAccess.resolvingSymlinks(at: root).standardizedFileURL
        guard Self.isContained(resolved, in: resolvedRoot) else { return nil }

        let children: [URL]
        do {
            children = try directoryAccess.contentsOfDirectory(at: candidate)
        } catch {
            return nil
        }
        try Task.checkCancellation()
        guard children.count <= limits.maximumDirectoriesPerRoot else { return nil }

        var kind: ProjectWorkspaceKind?
        var hasGit = false
        var latestModification: Date?

        for child in children {
            try Task.checkCancellation()
            let childURL = child.standardizedFileURL
            let fileName = childURL.lastPathComponent

            if !fileName.hasPrefix("."),
               let mtime = directoryAccess.modificationDate(at: childURL),
               latestModification == nil || mtime > latestModification! {
                latestModification = mtime
            }

            if kind == nil {
                switch fileName {
                case "package.json", "node_modules":
                    kind = .node
                case "pyproject.toml", "requirements.txt", "Pipfile", ".venv":
                    kind = .python
                case "Cargo.toml":
                    kind = .rust
                default:
                    if fileName.hasSuffix(".xcodeproj") {
                        kind = .xcode
                    }
                }
            }
            if fileName == ".git" {
                hasGit = true
            }
        }

        let resolvedKind = kind ?? (hasGit ? .git : nil)
        guard let resolvedKind else { return nil }

        for date in try recentWorkDates(in: candidate, children: children, hasGit: hasGit) {
            if latestModification.map({ date > $0 }) ?? true { latestModification = date }
        }

        try Task.checkCancellation()
        let measuredSize = try await sizer.measure(
            [.tree(candidate)],
            constrainedTo: root
        ).sizeBytes

        let fallbackMtime = directoryAccess.modificationDate(at: candidate)
        let name = candidate.lastPathComponent.isEmpty
            ? candidate.path
            : candidate.lastPathComponent

        return ProjectWorkspace(
            path: candidate,
            name: name,
            kind: resolvedKind,
            sizeBytes: measuredSize,
            lastModifiedAt: latestModification ?? fallbackMtime
        )
    }

    /// Folders whose dates say nothing about the user's own work.
    private static let generatedFolders: Set<String> = [
        "node_modules", "target", "build", "dist", "out", "vendor", "Pods",
        "DerivedData", "venv", "__pycache__", "coverage",
    ]
    private static let maximumDatedFolders = 12
    private static let maximumDatedEntriesPerFolder = 200

    /// Dates that show recent work the top-level listing misses. Editing
    /// `src/components/App.tsx` changes neither `src` nor the project folder,
    /// so this also looks at the files Git rewrites on every commit, checkout
    /// and staging, and one level into the source folders.
    private func recentWorkDates(
        in project: URL,
        children: [URL],
        hasGit: Bool
    ) throws -> [Date] {
        var dates: [Date] = []
        if hasGit {
            for file in [".git/index", ".git/logs/HEAD", ".git/HEAD"] {
                if let date = directoryAccess.modificationDate(at: project.appendingPathComponent(file)) {
                    dates.append(date)
                }
            }
        }
        let sourceFolders = children
            .map(\.standardizedFileURL)
            .filter {
                let name = $0.lastPathComponent
                return !name.hasPrefix(".")
                    && !Self.generatedFolders.contains(name)
                    && (try? directoryAccess.metadata(at: $0))?.kind == .directory
            }
            .sorted { $0.path < $1.path }
            .prefix(Self.maximumDatedFolders)
        for folder in sourceFolders {
            try Task.checkCancellation()
            for entry in directoryAccess.directoryContentsOrEmpty(at: folder)
                .prefix(Self.maximumDatedEntriesPerFolder)
                where !entry.lastPathComponent.hasPrefix(".") {
                if let date = directoryAccess.modificationDate(at: entry) {
                    dates.append(date)
                }
            }
        }
        return dates
    }

    private func checkpoint(_ index: Int) async throws {
        try Task.checkCancellation()
        if index > 0, index.isMultiple(of: 32) {
            await Task.yield()
            try Task.checkCancellation()
        }
    }

    private static func isContained(_ candidate: URL, in root: URL) -> Bool {
        let rootComponents = root.standardizedFileURL.pathComponents
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        return candidateComponents.count >= rootComponents.count
            && candidateComponents.prefix(rootComponents.count).elementsEqual(rootComponents)
    }
}
