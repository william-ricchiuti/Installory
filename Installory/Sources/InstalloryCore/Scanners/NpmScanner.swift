import Foundation

/// Scans globally installed npm packages by reading `package.json` files
/// from each known global `node_modules` directory.
///
/// No `npm` or `node` invocation is made. All data comes from reading
/// `package.json` files directly from known on-disk locations.
///
/// Each node_modules root is treated as a separate installation, so the
/// same package name across different Node installations (Homebrew, nvm, fnm,
/// nodenv, asdf, mise, Volta, a custom `~/.npm-global` prefix) produces
/// distinct `Package` rows tagged with the node_modules path as `qualifier`.
///
/// Global packages installed by pnpm and Bun are listed too, but as read-only:
/// npm can't remove them, and an `npm uninstall -g` for one of them could take
/// a same-named npm package instead.
public struct NpmScanner: PackageScanner, Sendable {
    public let manager: PackageManager = .npm

    private let directoryAccess: any DirectoryAccessProvider
    private let homeDirectory: URL
    private let environment: PackageManagerEnvironment

    private let denials = PermissionDenialRecorder()

    public init(
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        homeDirectory: URL = UserHome.directory,
        environment: PackageManagerEnvironment = .current
    ) {
        self.directoryAccess = directoryAccess
        self.homeDirectory = homeDirectory
        self.environment = environment
    }

    // MARK: - PackageScanner

    public func isAvailable() async -> Bool {
        guard !Task.isCancelled, let roots = try? globalRoots() else {
            return false
        }
        for root in roots {
            guard !Task.isCancelled else { return false }
            let exists = directoryAccess.fileExists(at: root.nodeModules)
            guard !Task.isCancelled else { return false }
            if exists { return true }
        }
        return false
    }

    public func scan() async throws -> [Package] {
        try Task.checkCancellation()
        denials.reset()
        let roots = try deduplicatedRoots(try globalRoots())
        var sizer = BoundedDirectorySizer(directoryAccess: directoryAccess)
        var seenIDs: Set<String> = []
        var packages: [Package] = []

        for root in roots {
            try Task.checkCancellation()
            for package in try await packagesIn(root: root, sizer: &sizer) {
                try Task.checkCancellation()
                if seenIDs.insert(package.id).inserted {
                    packages.append(package)
                }
            }
        }
        let sortedPackages = packages.sorted { $0.id < $1.id }
        try Task.checkCancellation()
        try denials.throwIfNothingFoundBecauseDenied(foundNothing: sortedPackages.isEmpty)
        return sortedPackages
    }

    // MARK: - Private

    /// One folder of globally installed packages and the tool that owns it.
    private struct GlobalRoot {
        enum Owner { case npm, pnpm, bun }

        let nodeModules: URL
        var owner: Owner = .npm
        /// When set, only these names were installed by the user; the rest of
        /// the folder is their dependencies.
        var requestedNames: Set<String>?
    }

    private var personalFolders: PersonalFolderLinkCheck {
        PersonalFolderLinkCheck(home: homeDirectory, directoryAccess: directoryAccess)
    }

    /// Returns every known global `node_modules` folder. Version folders are
    /// sorted for deterministic ordering across runs.
    private func globalRoots() throws -> [GlobalRoot] {
        try Task.checkCancellation()
        var directories: [URL] = [
            URL(fileURLWithPath: "/opt/homebrew/lib/node_modules"),
            URL(fileURLWithPath: "/usr/local/lib/node_modules"),
        ]

        // nvm: $NVM_DIR, else ~/.nvm (or ~/.config/nvm, where its installer
        // goes when XDG_CONFIG_HOME is set).
        let defaultNvm = homeDirectory.appendingPathComponent(".nvm")
        let nvm = environment.nvmDirectory(fallback: defaultNvm)
        var nvmDirectories = [nvm]
        if nvm == defaultNvm {
            nvmDirectories.append(homeDirectory.appendingPathComponent(".config/nvm"))
        }
        for directory in nvmDirectories {
            directories += try perVersion(
                in: directory.appendingPathComponent("versions/node"),
                subpaths: ["lib/node_modules"]
            )
        }

        // Other version managers keep one Node per version folder too.
        let versionRoots: [(path: String, subpaths: [String])] = [
            (".volta/tools/image/node", ["lib/node_modules"]),
            (".local/share/fnm/node-versions", ["installation/lib/node_modules"]),
            ("Library/Application Support/fnm/node-versions", ["installation/lib/node_modules"]),
            (".fnm/node-versions", ["installation/lib/node_modules"]),
            (".nodenv/versions", ["lib/node_modules"]),
            // Older asdf-nodejs releases point npm at a `.npm` folder inside the version.
            (".asdf/installs/nodejs", ["lib/node_modules", ".npm/lib/node_modules"]),
            (".local/share/mise/installs/node", ["lib/node_modules"]),
        ]
        for root in versionRoots {
            directories += try perVersion(
                in: homeDirectory.appendingPathComponent(root.path),
                subpaths: root.subpaths
            )
        }

        directories += try voltaPackageDirectories()

        // The prefix npm's own docs suggest for installing globals without sudo.
        directories.append(homeDirectory.appendingPathComponent(".npm-global/lib/node_modules"))

        var roots = directories.map { GlobalRoot(nodeModules: $0) }

        // Bun keeps its globals and all their dependencies side by side; the
        // folder's own package.json names the ones the user asked for.
        let bun = homeDirectory.appendingPathComponent(".bun/install/global")
        let bunManifest = bun.appendingPathComponent("package.json")
        if !personalFolders.leadsIntoPersonalFolder(bun),
           !personalFolders.leadsIntoPersonalFolder(bunManifest) {
            roots.append(GlobalRoot(
                nodeModules: bun.appendingPathComponent("node_modules"),
                owner: .bun,
                requestedNames: manifest(at: bunManifest)
                    .map { Set($0.dependencies) }
            ))
        }

        // pnpm: <pnpm home>/global/<store layout version>/node_modules
        for path in ["Library/pnpm/global", ".local/share/pnpm/global"] {
            roots += try perVersion(
                in: homeDirectory.appendingPathComponent(path),
                subpaths: ["node_modules"]
            ).map { GlobalRoot(nodeModules: $0, owner: .pnpm) }
        }

        try Task.checkCancellation()
        return roots.filter { !personalFolders.leadsIntoPersonalFolder($0.nodeModules) }
    }

    /// The `node_modules` folders inside each version folder of `root`. Real
    /// folders come before links to them (mise links `22` to `22.1.0`), so the
    /// real one is the one that names the packages.
    private func perVersion(in root: URL, subpaths: [String]) throws -> [URL] {
        try Task.checkCancellation()
        let versions = children(of: root).sorted(by: { $0.path < $1.path })
        try Task.checkCancellation()
        let links = versions.filter(isSymbolicLink)
        let linkPaths = Set(links.map(\.path))
        let ordered = versions.filter { !linkPaths.contains($0.path) } + links
        return ordered.flatMap { version in
            subpaths.map { version.appendingPathComponent($0) }
        }
    }

    /// Volta gives each `npm install -g` package a folder of its own:
    /// `~/.volta/tools/image/packages/<name>/lib/node_modules/<name>`.
    private func voltaPackageDirectories() throws -> [URL] {
        let root = homeDirectory.appendingPathComponent(".volta/tools/image/packages")
        var packages: [URL] = []
        for entry in children(of: root).sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            if entry.lastPathComponent.hasPrefix("@") {
                packages += children(of: entry).sorted(by: { $0.path < $1.path })
            } else {
                packages.append(entry)
            }
        }
        return packages.map { $0.appendingPathComponent("lib/node_modules") }
    }

    /// Lists a folder, unless a link along the way ends in a personal folder.
    private func children(of directory: URL) -> [URL] {
        guard !personalFolders.leadsIntoPersonalFolder(directory) else { return [] }
        return denials.contents(of: directory, using: directoryAccess)
    }

    /// Orders entries by path, with links under another name (`ts` leading to
    /// `typescript`) last, so a package listed once keeps its own name.
    private func ownNamesFirst(_ entries: [URL]) -> [URL] {
        let sorted = entries.sorted(by: { $0.path < $1.path })
        let renamed = Set(sorted.filter {
            directoryAccess.resolvingSymlinks(at: $0).lastPathComponent != $0.lastPathComponent
        }.map(\.path))
        return sorted.filter { !renamed.contains($0.path) } + sorted.filter { renamed.contains($0.path) }
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        (try? directoryAccess.metadata(at: url))?.kind == .symbolicLink
    }

    /// Returns the candidate folders with duplicates removed by resolved symlink path.
    /// The first candidate whose resolved path is unseen is kept; its pre-resolution
    /// URL is preserved so Package IDs remain stable across runs.
    private func deduplicatedRoots(_ candidates: [GlobalRoot]) throws -> [GlobalRoot] {
        var seenResolved: Set<String> = []
        var result: [GlobalRoot] = []
        for root in candidates {
            try Task.checkCancellation()
            let resolved = directoryAccess.resolvingSymlinks(at: root.nodeModules).path
            guard seenResolved.insert(resolved).inserted else { continue }
            result.append(root)
        }
        try Task.checkCancellation()
        return result
    }

    private func packagesIn(
        root: GlobalRoot,
        sizer: inout BoundedDirectorySizer
    ) async throws -> [Package] {
        try Task.checkCancellation()
        let nodeModulesDir = root.nodeModules
        let entries = denials.contents(of: nodeModulesDir, using: directoryAccess)
        try Task.checkCancellation()
        var packages: [Package] = []
        var seenResolvedPaths: Set<String> = []

        for entry in ownNamesFirst(entries) {
            try Task.checkCancellation()
            let entryName = entry.lastPathComponent
            guard !entryName.hasPrefix(".") else { continue }

            if entryName.hasPrefix("@") {
                // Scoped directory — each immediate child is a package
                let children = children(of: entry)
                try Task.checkCancellation()
                for child in children.sorted(by: { $0.path < $1.path }) {
                    try Task.checkCancellation()
                    let childName = child.lastPathComponent
                    guard !childName.hasPrefix(".") else { continue }
                    let fullName = "\(entryName)/\(childName)"
                    guard root.requestedNames?.contains(fullName) != false else { continue }
                    let resolved = directoryAccess.resolvingSymlinks(at: child).path
                    guard seenResolvedPaths.insert(resolved).inserted else { continue }
                    if let pkg = try await makePackage(
                        packageDir: child,
                        packageName: fullName,
                        root: root,
                        sizer: &sizer
                    ) {
                        packages.append(pkg)
                    }
                }
            } else {
                guard root.requestedNames?.contains(entryName) != false else { continue }
                let resolved = directoryAccess.resolvingSymlinks(at: entry).path
                guard seenResolvedPaths.insert(resolved).inserted else { continue }
                if let pkg = try await makePackage(
                    packageDir: entry,
                    packageName: entryName,
                    root: root,
                    sizer: &sizer
                ) {
                    packages.append(pkg)
                }
            }
        }
        try Task.checkCancellation()
        return packages
    }

    private func makePackage(
        packageDir: URL,
        packageName: String,
        root: GlobalRoot,
        sizer: inout BoundedDirectorySizer
    ) async throws -> Package? {
        let nodeModulesDir = root.nodeModules
        let packageJsonURL = packageDir.appendingPathComponent("package.json")
        var version: String?
        var summary: String?
        var dependencies: [String] = []
        var installedAt: Date?
        var sizeBytes: Int64?

        // `npm link` leaves a link to the project itself. When that project is
        // in Documents or another personal folder, list the link by name and
        // read nothing behind it.
        if !personalFolders.leadsIntoPersonalFolder(packageDir) {
            guard let manifest = manifest(at: packageJsonURL) else { return nil }
            try Task.checkCancellation()
            version = manifest.version
            summary = manifest.description
            dependencies = manifest.dependencies
            installedAt = directoryAccess.modificationDate(at: packageJsonURL)
            sizeBytes = try await sizer.measure(
                [.tree(packageDir)],
                constrainedTo: nodeModulesDir
            ).sizeBytes
        }

        return Package(
            id: "npm:\(nodeModulesDir.path):\(packageName)",
            manager: .npm,
            qualifier: nodeModulesDir.path,
            // npm knows a global by its folder name. The name inside
            // package.json differs for aliases (`npm i -g ts4@npm:typescript@4`),
            // and removing by that name would take a different package.
            name: packageName,
            version: version ?? "unknown",
            installPath: packageDir,
            installedAt: installedAt,
            installedAtConfidence: .low,
            sizeBytes: sizeBytes,
            isExplicit: true,
            isReadOnly: root.owner != .npm,
            dependencies: dependencies,
            lastSeen: Date(),
            summary: summary
        )
    }

    private func manifest(at url: URL) -> PackageManifest? {
        guard let data = try? directoryAccess.data(contentsOf: url) else { return nil }
        return PackageManifest(data)
    }
}

// MARK: - package.json format

/// The parts of `package.json` the inventory uses. Fields are read one by one,
/// so an odd value in one (old packages have `"dependencies": []`) doesn't
/// hide the package.
private struct PackageManifest {
    let version: String?
    let description: String?
    /// Names this package needs at runtime, sorted because JSON key order isn't
    /// stable: regular, optional, and required peer dependencies. A peer is
    /// looked up next to the package, so for a global package it is the other
    /// global that would be missed.
    let dependencies: [String]

    init?(_ data: Data) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        version = (root["version"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        description = (root["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        func names(_ key: String) -> Set<String> {
            Set((root[key] as? [String: Any] ?? [:]).keys)
        }
        let peerDetails = root["peerDependenciesMeta"] as? [String: Any] ?? [:]
        let optionalPeers = Set(peerDetails.filter { _, value in
            (value as? [String: Any])?["optional"] as? Bool == true
        }.keys)
        dependencies = names("dependencies")
            .union(names("optionalDependencies"))
            .union(names("peerDependencies").subtracting(optionalPeers))
            .subtracting([root["name"] as? String ?? ""])
            .sorted()
    }
}
