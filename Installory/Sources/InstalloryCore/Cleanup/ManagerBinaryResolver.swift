import Foundation

extension PackageManager {
    /// Whether this manager's scanner emits one package row per installation, recording
    /// which one in `Package.qualifier`. Generated scripts must group these managers by
    /// qualifier and target each installation explicitly — see ``ManagerBinaryResolver``.
    var groupsByQualifier: Bool {
        switch self {
        case .pip, .npm, .gem, .agentSkill, .agentCli, .editorExtension: return true
        case .brew, .brewCask, .pipx, .uv, .cargo, .mas: return false
        }
    }
}

/// Resolves which manager client a generated command should invoke, given the
/// qualifier a scanner recorded on a package.
///
/// `NpmScanner` and `GemScanner` deliberately emit one row per qualifier — one
/// per nvm/Volta Node version, one per rbenv Ruby version. A bare `npm uninstall -g foo`
/// runs against whichever `npm` happens to be first on `PATH`, so selecting the same
/// package from two Node installs produces two identical commands that both target the
/// same install: one copy survives while the user believes both were removed.
///
/// This type is pure and filesystem-free: it derives paths from the qualifier's shape
/// alone. It never checks whether the resolved binary exists — the generated script is
/// reviewed and run by the user, and a wrong-but-visible absolute path is far safer
/// than a silently wrong-target removal.
public enum ManagerBinaryResolver {

    /// Every global `node_modules` root `NpmScanner` discovers — Homebrew prefixes,
    /// nvm versions, Volta images — has the shape `<prefix>/lib/node_modules`, so the
    /// colocated client is `<prefix>/bin/npm`.
    ///
    /// Returns the ambient `"npm"` when there is no qualifier, when the qualifier does
    /// not have that shape, or when the folder only holds packages and no Node.
    public static func npm(forQualifier qualifier: String?) -> String {
        guard let prefix = nodePrefix(forQualifier: qualifier), hasOwnNpm(prefix) else { return "npm" }
        return prefix.appendingPathComponent("bin/npm").path
    }

    /// The full `npm` command line for one global package, tied to one Node install.
    ///
    /// Calling `<prefix>/bin/npm` by its path is not enough: that file starts with
    /// `#!/usr/bin/env node`, and npm takes its global folder from the Node that runs
    /// it, which is whichever one is first on `PATH`. So the matching Node goes first
    /// on `PATH`, and `--prefix` names the folder in case `~/.npmrc` sets another one.
    ///
    /// Volta keeps its own record of every global package, so npm can't add or remove
    /// one there. `volta install` and `volta uninstall` take the same words.
    static func npmGlobalCommand(_ verb: String, target: String, qualifier: String?) -> String {
        if let home = voltaHome(forPackageQualifier: qualifier) {
            return "VOLTA_HOME=\(shellArgument(home)) volta \(verb) \(shellArgument(target))"
        }
        let command = "\(shellArgument(npm(forQualifier: qualifier))) \(verb) -g \(shellArgument(target))"
        guard let folder = nodePrefix(forQualifier: qualifier) else { return command }
        let prefix = folder.path
        guard hasOwnNpm(folder) else { return "\(command) --prefix \(shellArgument(prefix))" }
        return "PATH=\(shellArgument(prefix + "/bin")):\"$PATH\" \(command) --prefix \(shellArgument(prefix))"
    }

    /// The other tools whose global packages are listed among the npm rows.
    enum OtherNodeManager: String {
        case pnpm, bun
    }

    /// pnpm or Bun, when the recorded folder is one of theirs.
    static func otherNodeManager(forQualifier qualifier: String?) -> OtherNodeManager? {
        guard let path = normalized(qualifier)?.path else { return nil }
        if path.contains("/pnpm/global/") { return .pnpm }
        if path.hasSuffix("/.bun/install/global/node_modules") { return .bun }
        return nil
    }

    /// The `brew` that owns a formula or cask. A Mac moved over from Intel can have two
    /// Homebrews, and the one first on `PATH` doesn't know the other one's packages.
    static func brew(forInstallPath path: URL?) -> String {
        guard let path = path?.standardizedFileURL.path else { return "brew" }
        for prefix in ["/opt/homebrew", "/usr/local"] {
            for folder in ["Cellar", "Caskroom"] where path.hasPrefix("\(prefix)/\(folder)/") {
                return "\(prefix)/bin/brew"
            }
        }
        return "brew"
    }

    /// How a `gem` command should be scoped to a particular Ruby installation.
    ///
    /// Gem specification directories under a Ruby prefix look like
    /// `<prefix>/lib/ruby/gems/<api-version>/specifications`. For rbenv the client is
    /// `<prefix>/bin/gem`. Homebrew shares one `gems` folder between all its Rubies and
    /// doesn't link them into `<prefix>/bin`, so there the client is the one that belongs
    /// to the API version, `<prefix>/opt/ruby@3.4/bin/gem`. Other roots
    /// (`/Library/Ruby/Gems/…`, `~/.gem/ruby/…`) have no client of their own and use the
    /// ambient `gem`. Every command also gets `--install-dir`, so it can only touch the
    /// gem folder the scanner found.
    public struct GemCommand: Sendable, Equatable {
        /// `"gem"`, or an absolute path to the client colocated with the qualifier.
        public let binary: String
        /// The gem root to pass to `--install-dir`; nil when the scanner recorded none.
        public let installDir: String?

        public static let ambient = GemCommand(binary: "gem", installDir: nil)
    }

    public static func gem(forQualifier qualifier: String?) -> GemCommand {
        guard let specifications = normalized(qualifier),
              specifications.lastPathComponent == "specifications"
        else { return .ambient }

        let gemRoot = specifications.deletingLastPathComponent()

        if let prefix = rubyPrefix(forGemRoot: gemRoot) {
            return GemCommand(
                binary: gemClient(prefix: prefix, gemRoot: gemRoot),
                installDir: gemRoot.path
            )
        }
        return GemCommand(binary: "gem", installDir: gemRoot.path)
    }

    // MARK: - Private

    private static func normalized(_ qualifier: String?) -> URL? {
        guard let qualifier, !qualifier.isEmpty else { return nil }
        return URL(fileURLWithPath: qualifier).standardizedFileURL
    }

    /// `<prefix>/lib/node_modules` → `<prefix>`
    private static func nodePrefix(forQualifier qualifier: String?) -> URL? {
        guard let nodeModules = normalized(qualifier),
              nodeModules.lastPathComponent == "node_modules"
        else { return nil }

        let lib = nodeModules.deletingLastPathComponent()
        guard lib.lastPathComponent == "lib" else { return nil }

        let prefix = lib.deletingLastPathComponent()
        return prefix.path == "/" ? nil : prefix
    }

    /// False for folders that only hold packages: `~/.npm-global`, which npm's docs
    /// suggest, and the `.npm` folder older asdf versions keep next to each Node.
    private static func hasOwnNpm(_ prefix: URL) -> Bool {
        ![".npm-global", ".npm"].contains(prefix.lastPathComponent)
    }

    /// `~/.volta/tools/image/packages/<name>/lib/node_modules` → `~/.volta`
    private static func voltaHome(forPackageQualifier qualifier: String?) -> String? {
        guard let path = normalized(qualifier)?.path,
              let image = path.range(of: "/.volta/tools/image/packages/") else { return nil }
        return path[..<image.lowerBound] + "/.volta"
    }

    private static func gemClient(prefix: URL, gemRoot: URL) -> String {
        let api = gemRoot.lastPathComponent.split(separator: ".")
        if prefix.path == "/opt/homebrew" || prefix.path == "/usr/local",
           api.count >= 2, api.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            return prefix.appendingPathComponent("opt/ruby@\(api[0]).\(api[1])/bin/gem").path
        }
        return prefix.appendingPathComponent("bin/gem").path
    }

    /// `<prefix>/lib/ruby/gems/<api-version>` (or `<prefix>/lib/ruby/gems`) → `<prefix>`
    private static func rubyPrefix(forGemRoot gemRoot: URL) -> URL? {
        var candidate = gemRoot
        // Homebrew and rbenv both nest an API-version directory under `gems`;
        // `GemScanner` also accepts a `specifications` dir directly under `gems`.
        if candidate.lastPathComponent != "gems" {
            candidate = candidate.deletingLastPathComponent()
        }
        guard candidate.lastPathComponent == "gems" else { return nil }

        let ruby = candidate.deletingLastPathComponent()
        guard ruby.lastPathComponent == "ruby" else { return nil }

        let lib = ruby.deletingLastPathComponent()
        guard lib.lastPathComponent == "lib" else { return nil }

        let prefix = lib.deletingLastPathComponent()
        return prefix.path == "/" ? nil : prefix
    }
}
