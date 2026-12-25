import Foundation

/// A single entry in the denylist, matching packages by manager and name pattern.
public struct DenylistEntry: Sendable {
    /// The package manager this entry applies to.
    public let manager: PackageManager
    /// Exact package name or glob pattern. A trailing `*` acts as a prefix wildcard —
    /// e.g., `python@*` matches `python@3.12`, `python@3.13`, etc.
    public let namePattern: String
    /// Human-readable explanation shown in the generated script comment.
    public let reason: String

    public init(manager: PackageManager, namePattern: String, reason: String) {
        self.manager = manager
        self.namePattern = namePattern
        self.reason = reason
    }

    func matches(_ package: Package) -> Bool {
        guard package.manager == manager else { return false }
        if namePattern.hasSuffix("*") {
            return package.name.hasPrefix(String(namePattern.dropLast()))
        }
        // Python tools spell their own names in several ways (`pre_commit`).
        return package.name == namePattern
            || PackageIdentity.normalizedName(package.name, manager: manager) == namePattern
    }
}

/// Identifies packages that, while removable, are so commonly required that Installory
/// renders them as commented-out warnings rather than active uninstall commands.
///
/// Default entries are defined in Core so cleanup behavior is deterministic and
/// does not depend on an app bundle resource.
public struct Denylist: Sendable {
    private let entries: [DenylistEntry]
    private let cautionEntries: [DenylistEntry]

    /// Built-in denylist covering common essentials across Homebrew, pip, and npm.
    public static let `default` = Denylist(entries: [
        // Homebrew formulae
        .init(manager: .brew, namePattern: "git",             reason: "required by many development tools"),
        .init(manager: .brew, namePattern: "curl",            reason: "required by many tools and scripts"),
        .init(manager: .brew, namePattern: "wget",            reason: "required by many download scripts"),
        .init(manager: .brew, namePattern: "openssl",         reason: "required by many tools and libraries"),
        .init(manager: .brew, namePattern: "openssl@*",       reason: "required by many tools and libraries"),
        .init(manager: .brew, namePattern: "ca-certificates", reason: "required for TLS verification"),
        .init(manager: .brew, namePattern: "gnupg",           reason: "required for package verification"),
        .init(manager: .brew, namePattern: "gpg",             reason: "required for package verification"),
        .init(manager: .brew, namePattern: "python@*",        reason: "removing Python can break many tools"),
        .init(manager: .brew, namePattern: "node",            reason: "many development tools depend on Node"),
        .init(manager: .brew, namePattern: "node@*",          reason: "many development tools depend on Node"),
        .init(manager: .brew, namePattern: "ffmpeg",          reason: "commonly depended on by media tools"),
        .init(manager: .brew, namePattern: "sqlite",          reason: "required by Python and many applications"),
        // Shells: without its shell, a new Terminal window can't open.
        .init(manager: .brew, namePattern: "bash",            reason: "your Terminal may start with this shell"),
        .init(manager: .brew, namePattern: "zsh",             reason: "your Terminal may start with this shell"),
        .init(manager: .brew, namePattern: "fish",            reason: "your Terminal may start with this shell"),
        .init(manager: .brew, namePattern: "nushell",         reason: "your Terminal may start with this shell"),
        // pip interpreter-level packages
        .init(manager: .pip, namePattern: "pip",              reason: "removing pip breaks the interpreter"),
        .init(manager: .pip, namePattern: "setuptools",       reason: "required for installing Python packages"),
        .init(manager: .pip, namePattern: "wheel",            reason: "required for building Python packages"),
        // npm globals
        .init(manager: .npm, namePattern: "npm",              reason: "removing npm breaks package management"),
        .init(manager: .npm, namePattern: "corepack",         reason: "required for package manager shims"),
        // Ruby
        .init(manager: .gem, namePattern: "bundler",          reason: "Ruby projects use it to load their gems"),
    ], cautionEntries: defaultCautionEntries)

    /// Tools that work behind the scenes, where no package manager records who
    /// uses them. They can be removed, but Installory never calls them safe.
    private static let defaultCautionEntries: [DenylistEntry] = {
        var entries: [DenylistEntry] = []
        func add(_ manager: PackageManager, _ names: [String], _ reason: String) {
            entries += names.map { DenylistEntry(manager: manager, namePattern: $0, reason: reason) }
        }
        let versions = "It installs or switches versions of other tools, and Installory may not see everything it manages"
        add(.brew, [
            "fnm", "nvm", "nodenv", "volta", "n", "asdf", "mise", "pyenv", "pyenv-virtualenv", "uv", "pipx",
            "rbenv", "chruby", "ruby-install", "jenv", "goenv", "tfenv", "rustup", "rustup-init",
        ], versions)
        add(.npm, ["n"], versions)
        add(.cargo, ["fnm", "mise", "uv"], versions)
        for manager in [PackageManager.pip, .pipx, .uv] {
            add(manager, ["uv", "pipx", "virtualenv", "virtualenvwrapper"], versions)
        }
        add(.brew, [
            "ruby", "ruby@*", "rust", "go", "go@*", "openjdk", "openjdk@*", "bun", "deno", "perl", "php", "php@*",
        ], "Your projects and scripts may run on it, and Installory can\u{2019}t see those")
        add(.brew, ["pnpm", "yarn", "coreutils"], "Your projects and scripts may call it, and Installory can\u{2019}t see those")
        let installs = "Your projects may install their packages with it"
        add(.npm, ["pnpm", "yarn"], installs)
        add(.brew, ["poetry", "pipenv", "pdm", "cocoapods", "composer", "maven", "gradle"], installs)
        for manager in [PackageManager.pip, .pipx, .uv] {
            add(manager, ["poetry", "pipenv", "pdm"], installs)
        }
        add(.gem, ["cocoapods"], installs)
        // They keep running after the install, and other programs connect to them.
        add(.brew, [
            "postgresql", "postgresql@*", "mysql", "mysql@*", "mariadb", "mariadb@*", "mongodb-community",
            "mongodb-community@*", "redis", "redis@*", "valkey", "memcached", "rabbitmq", "nginx", "httpd", "caddy",
            "dnsmasq", "ollama", "tailscale", "cloudflared", "syncthing",
        ], "It can run in the background, where your projects or other apps may use it")
        add(.npm, ["pm2"], "It can run in the background, where your projects or other apps may use it")
        // Lines in a shell's start-up file: each new window would show an error.
        let terminal = "Your Terminal may load it each time you open a window"
        add(.brew, [
            "starship", "zoxide", "fzf", "direnv", "atuin", "oh-my-posh", "powerlevel10k", "zsh-autosuggestions",
            "zsh-syntax-highlighting", "zsh-fast-syntax-highlighting", "zsh-history-substring-search", "antidote",
            "antigen", "sheldon", "mcfly", "thefuck",
        ], terminal)
        add(.cargo, ["starship", "zoxide", "atuin", "sheldon"], terminal)
        // Pythons and Rubies built by pyenv or rbenv keep using these libraries.
        add(.brew, [
            "readline", "xz", "zlib", "bzip2", "libffi", "libyaml", "gmp", "ncurses", "tcl-tk", "tcl-tk@*",
        ], "Python or Ruby versions built on this Mac may use it")
        add(.cargo, ["sccache"], "Rust may be set up to build with it")
        add(.brew, ["sccache", "ccache"], "Your builds may be set up to use it")
        add(.brew, ["gh", "git-lfs", "git-delta", "git-credential-manager", "pinentry", "pinentry-mac",
                    "pre-commit", "lefthook", "git-crypt", "git-secrets", "glab"],
            "Git may be set up to use it")
        add(.cargo, ["git-delta"], "Git may be set up to use it")
        for manager in [PackageManager.pip, .pipx, .uv] {
            add(manager, ["pre-commit"], "Git may be set up to use it")
        }
        add(.brew, ["docker", "docker-compose", "docker-buildx", "docker-credential-helper", "colima", "lima", "podman"],
            "Your containers may need it")
        // Gems that are installed together with Ruby itself. The scanner can't
        // tell them from gems the user added.
        add(.gem, [
            "abbrev", "base64", "benchmark", "bigdecimal", "csv", "debug", "drb", "fiddle", "getoptlong", "irb",
            "logger", "matrix", "minitest", "mutex_m", "net-ftp", "net-imap", "net-pop", "net-smtp", "nkf",
            "observer", "ostruct", "power_assert", "prime", "pstore", "racc", "rake", "rbs", "rdoc", "readline",
            "reline", "repl_type_completor", "rexml", "rinda", "rss", "syslog", "test-unit", "typeprof",
        ], "It usually comes with Ruby itself, and Ruby scripts may need it")
        return entries
    }()

    /// - Parameters:
    ///   - entries: Packages to leave alone; scripts comment them out.
    ///   - cautionEntries: Packages that are never called safe but can still be
    ///     removed. `reason` is shown to the user as it is.
    public init(entries: [DenylistEntry], cautionEntries: [DenylistEntry] = []) {
        self.entries = entries
        self.cautionEntries = cautionEntries
    }

    /// Why a package needs care although nothing in the inventory uses it, or
    /// `nil` when it isn't on the caution list.
    public func cautionReason(for package: Package) -> String? {
        cautionEntries.first { $0.matches(package) }?.reason
    }

    /// Returns `true` if the package matches any entry for its manager.
    public func isDenylisted(_ package: Package) -> Bool {
        entries.contains { $0.matches(package) }
    }

    /// Returns the reason string for the first matching entry, or `nil` if not denylisted.
    public func reason(for package: Package) -> String? {
        entries.first { $0.matches(package) }?.reason
    }
}
