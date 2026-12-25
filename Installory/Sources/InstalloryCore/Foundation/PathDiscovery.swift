import Foundation

/// Locates package manager directories by checking known on-disk prefixes.
///
/// All discovery is pure filesystem existence checking via `checkExists`.
/// No external binaries are invoked and no directory contents are read.
///
/// The `checkExists` closure is injected so tests can supply a fake
/// filesystem without depending on what's actually installed.
public struct PathDiscovery: Sendable {

    private let checkExists: @Sendable (String) -> Bool
    private let environment: PackageManagerEnvironment
    private let homeDirectory: URL

    /// Creates a `PathDiscovery` backed by a real or fake filesystem.
    ///
    /// - Parameters:
    ///   - environment: Package-manager root overrides inherited by the app.
    ///   - homeDirectory: The user's home directory used for default roots.
    ///   - checkExists: Returns `true` if the given absolute path exists.
    public init(
        environment: PackageManagerEnvironment = .current,
        homeDirectory: URL = UserHome.directory,
        checkExists: @Sendable @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        self.environment = environment
        self.homeDirectory = homeDirectory
        self.checkExists = checkExists
    }

    // MARK: - Homebrew

    /// All Homebrew prefix directories present on this system.
    ///
    /// Checks Apple Silicon (`/opt/homebrew`) first, then Intel (`/usr/local`).
    /// Both can coexist on Apple Silicon Macs running Rosetta workloads.
    public var homebrewPrefixes: [URL] {
        ["/opt/homebrew", "/usr/local"]
            .filter { checkExists($0) }
            .map { URL(fileURLWithPath: $0) }
    }

    // MARK: - Other managers

    /// Resolves a managed directory to a URL, or `nil` if the directory
    /// does not exist on this system.
    public func locate(_ kind: ManagerDirectory) -> URL? {
        let fallback = URL(
            fileURLWithPath: kind.candidatePath(home: homeDirectory.path),
            isDirectory: true
        )
        let candidate: URL
        switch kind {
        case .cargoHome:
            candidate = environment.cargoHome(fallback: fallback)
        case .pyenvVersions:
            let fallbackRoot = homeDirectory.appendingPathComponent(".pyenv")
            candidate = environment.pyenvRoot(fallback: fallbackRoot)
                .appendingPathComponent("versions")
        case .nvmNode:
            let fallbackRoot = homeDirectory.appendingPathComponent(".nvm")
            candidate = environment.nvmDirectory(fallback: fallbackRoot)
                .appendingPathComponent("versions/node")
        case .pipxVenvs:
            return environment.pipxHomes(homeDirectory: homeDirectory)
                .map { $0.appendingPathComponent("venvs") }
                .first { checkExists($0.path) }
        case .voltaNode, .bunGlobal, .rbenvVersions:
            candidate = fallback
        }

        guard checkExists(candidate.path) else { return nil }
        return candidate
    }
}

// MARK: - ManagerDirectory

/// The package-manager-specific directories PathDiscovery can locate.
///
/// Homebrew is handled separately via `homebrewPrefixes` because it has
/// two canonical prefixes (Apple Silicon and Intel) that may both be present.
public enum ManagerDirectory: CaseIterable, Sendable {
    case cargoHome       // ~/.cargo
    case pyenvVersions   // ~/.pyenv/versions
    case nvmNode         // ~/.nvm/versions/node
    case voltaNode       // ~/.volta/tools/image/node
    case bunGlobal       // ~/.bun/install/global
    case pipxVenvs       // ~/.local/pipx/venvs
    case rbenvVersions   // ~/.rbenv/versions

    /// The absolute path to check for this directory.
    public func candidatePath(home: String) -> String {
        switch self {
        case .cargoHome:      return "\(home)/.cargo"
        case .pyenvVersions:  return "\(home)/.pyenv/versions"
        case .nvmNode:        return "\(home)/.nvm/versions/node"
        case .voltaNode:      return "\(home)/.volta/tools/image/node"
        case .bunGlobal:      return "\(home)/.bun/install/global"
        case .pipxVenvs:      return "\(home)/.local/pipx/venvs"
        case .rbenvVersions:  return "\(home)/.rbenv/versions"
        }
    }
}

// MARK: - Personal folders behind links

/// Spots links that lead into a personal folder.
///
/// `PersonalFolders` goes by a folder's own path, so `~/code` passes even when
/// it is a link to `~/Documents/code`. This check follows the link first.
struct PersonalFolderLinkCheck: Sendable {
    let home: URL
    let directoryAccess: any DirectoryAccessProvider

    /// True when `url` isn't written as a path in a personal folder but ends
    /// up in one (or in a different one) once links are followed.
    func leadsIntoPersonalFolder(_ url: URL) -> Bool {
        let resolved = directoryAccess.resolvingSymlinks(at: url)
        guard resolved.path != url.path,
              let target = personalFolder(containing: resolved) else { return false }
        guard target == personalFolder(containing: url) else { return true }
        // Library holds a few tool folders next to Mail, Messages, browser data
        // and iCloud Drive. A tool folder there doesn't open up the rest.
        return target == "library" && libraryFolder(containing: resolved) != libraryFolder(containing: url)
    }

    /// Leaves out links into a personal folder, such as `~/.claude` kept in
    /// `~/Documents/dotfiles`, unless the user allowed that place itself.
    func withoutLinksToPersonalFolders(_ candidates: [URL], granted: [URL]) -> [URL] {
        let allowed = granted.filter { personalFolder(containing: $0) != nil }.map(\.standardizedFileURL.pathComponents)
        return candidates.filter { candidate in
            guard leadsIntoPersonalFolder(candidate) else { return true }
            let target = directoryAccess.resolvingSymlinks(at: candidate).standardizedFileURL.pathComponents
            return allowed.contains { target.starts(with: $0) }
        }
    }

    /// The part of `~/Library` that `url` is in: `pnpm`, or for the shared
    /// parent folder one step more, `application support/fnm`.
    private func libraryFolder(containing url: URL) -> [String] {
        let path = url.standardizedFileURL.pathComponents
        for home in [home, directoryAccess.resolvingSymlinks(at: home)] {
            let homePath = home.standardizedFileURL.pathComponents
            guard path.starts(with: homePath) else { continue }
            let inside = path.dropFirst(homePath.count + 1).map { $0.lowercased() }
            return Array(inside.prefix(inside.first == "application support" ? 2 : 1))
        }
        return []
    }

    /// The lowercased name of the personal folder that `url` is, or is inside.
    /// Case is ignored because the default Mac file system ignores it.
    func personalFolder(containing url: URL) -> String? {
        let path = url.standardizedFileURL.pathComponents
        for home in [home, directoryAccess.resolvingSymlinks(at: home)] {
            let homePath = home.standardizedFileURL.pathComponents
            guard path.count > homePath.count,
                  path.prefix(homePath.count).elementsEqual(homePath) else { continue }
            let name = path[homePath.count]
            let lowered = name.lowercased()
            if PersonalFolders.isPersonal(home.appendingPathComponent(name), home: home)
                || PersonalFolders.names.contains(where: { $0.lowercased() == lowered }) {
                return lowered
            }
        }
        return nil
    }
}
