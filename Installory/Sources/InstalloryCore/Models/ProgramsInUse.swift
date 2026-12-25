import Foundation

/// Programs that the user's own AI tools start: MCP servers, hooks, and the AI
/// tools themselves.
///
/// Package metadata never records this, so `uv` looks unused even when an MCP
/// server is started with `uvx`. Build one from the AI-setup audit and pass it
/// to the verdict, orphan and free-up-space functions.
///
/// Pure value: it only reads the already-parsed audit, never the filesystem.
/// Matching is by name, so it can be wrong in the careful direction only: a
/// match never makes a package look safer.
public struct ProgramsInUse: Sendable, Equatable {
    /// Nothing known. The default everywhere, for example when AI setup hasn't
    /// been checked.
    public static let none = ProgramsInUse()

    /// Each dictionary maps a name to a plain sentence saying what uses it.
    private var programs: [String: String] = [:]
    private var npmPackages: [String: String] = [:]
    private var pythonPackages: [String: String] = [:]
    private var appBundles: [String: String] = [:]
    /// Pythons that are started by full path from a folder that others share.
    private var pythons: [String: String] = [:]
    /// `bin` folders that belong to one Python or environment, with anything
    /// started from there.
    private var binDirectories: [String: String] = [:]

    public init() {}

    /// Reads enabled MCP servers, hooks, and which AI tools are set up.
    /// Pass `nil` when there is no audit; the result is then the same as `none`.
    public init(audit: AgentConfigAudit?) {
        self.init(
            servers: audit?.servers ?? [],
            permissionProfiles: audit?.permissionProfiles ?? [],
            instructionFiles: audit?.instructionFiles ?? []
        )
    }

    public init(
        servers: [MCPServerEntry],
        permissionProfiles: [PermissionProfile] = [],
        instructionFiles: [InstructionFile] = []
    ) {
        // The first match wins, so the most specific reasons go in first.
        for server in servers where server.enabled && server.transport == .stdio {
            guard let command = server.command else { continue }
            let use = "Your MCP server \u{201C}\(UntrustedText.singleLine(server.name, limit: 60))\u{201D} in \(server.client.displayName) uses it"
            record(words: [command] + server.args, use: use)
        }
        for profile in permissionProfiles {
            let use = "A hook in \(profile.tool.displayName) uses it"
            // "(prompt hook)" and similar stand for hooks that run no program.
            for command in profile.hooks.flatMap(\.commands) where !command.hasSuffix(" hook)") {
                record(shell: command, use: use)
            }
        }

        // Settings that belong to this user. A shared project file only shows
        // that someone on the project uses the tool.
        let clients = servers.filter { $0.scope.kind != .project }.map { ($0.client.displayName, $0.client.rawValue) }
            + permissionProfiles.filter { $0.scope.kind != .project }.map { ($0.tool.displayName, $0.tool.rawValue) }
            + instructionFiles.filter { $0.scope.kind == .user }.map { ($0.tool.displayName, $0.tool.rawValue) }
        for (displayName, client) in clients {
            for name in Self.packagesByClient[client] ?? [] {
                add(name, to: \.programs, use: "\(displayName) is set up on this Mac")
            }
        }
    }

    /// Why this package counts as in use, or `nil` when nothing is known.
    public func reason(for package: Package) -> String? {
        let name = package.name.lowercased()
        switch package.manager {
        case .mas, .agentSkill, .agentCli, .editorExtension:
            return nil
        case .npm:
            if let use = npmPackages[name] ?? programs[name] { return use }
            return Self.scopedProgramNames(of: name).lazy.compactMap { programs[$0] }.first
        case .pip, .pipx, .uv:
            if let use = pythonPackages[PackageIdentity.normalizedName(name, manager: .pip)] ?? programs[name] {
                return use
            }
            if package.manager == .pip {
                return package.qualifier.flatMap(pythonUse(ofInterpreter:))
            }
            return artifactUse(of: package)
        case .brew, .brewCask:
            if let use = programs[name] { return use }
            // `openjdk@21` is started as plain `java`, `node@22` as `node`.
            if let use = name.split(separator: "@").first.flatMap({ programs[String($0)] }) { return use }
            return package.manager == .brewCask
                ? package.artifactPaths?.lazy.compactMap { appBundles[Self.lastComponent(of: $0)] }.first
                : nil
        case .cargo:
            return programs[name] ?? artifactUse(of: package)
        case .gem:
            return programs[name]
        }
    }

    /// Whether something starts this very Python, or a script next to it.
    private func pythonUse(ofInterpreter interpreter: String) -> String? {
        let path = Self.homeRelative(interpreter)
        let folder = Self.directory(of: path)
        if let use = binDirectories[folder] ?? pythons[path] { return use }
        // `python3` and `python` are links to one of the versions beside them,
        // and the path doesn't say which.
        let links = ["\(folder)/python3", "\(folder)/python"]
        if let use = links.lazy.compactMap({ pythons[$0] }).first { return use }
        return links.contains(path) ? pythons.first { $0.key.hasPrefix("\(folder)/python") }?.value : nil
    }

    // MARK: - Recording

    private func artifactUse(of package: Package) -> String? {
        package.artifactPaths?.lazy.compactMap { programs[Self.lastComponent(of: $0)] }.first
    }

    private mutating func add(
        _ name: String,
        to keyPath: WritableKeyPath<ProgramsInUse, [String: String]>,
        use: String
    ) {
        let key = name.lowercased()
        guard !key.isEmpty, self[keyPath: keyPath][key] == nil else { return }
        self[keyPath: keyPath][key] = use
    }

    /// Records one program call: the program first, then its arguments.
    private mutating func record(words: [String], use: String, depth: Int = 0) {
        guard depth < 5 else { return }
        var words = words.prefix(200)
        // `"$(jq -r .file)"` runs a program of its own.
        for word in words {
            if let inner = word.range(of: "$(") {
                record(shell: String(word[inner.upperBound...]), use: use, depth: depth + 1)
            }
        }
        // Skip `FOO=bar`, shell keywords, and launchers that start something else.
        while let first = words.first {
            let launcher = Self.lastComponent(of: first)
            guard Self.isAssignment(first) || Self.launchers.contains(launcher) else { break }
            words.removeFirst()
            while let option = words.first,
                  option.hasPrefix("-") || option == "{}" || option.first?.isNumber == true {
                words.removeFirst()
                if Self.launcherOptionsWithValue[launcher]?.contains(option) == true { words = words.dropFirst() }
            }
        }
        guard let first = words.first else { return }
        let arguments = Array(words.dropFirst())
        // Some people write a whole line, such as "npx -y", as the command. A
        // full path may hold spaces of its own, so that is tried both ways.
        if first.contains(where: \.isWhitespace) {
            let split = first.split(whereSeparator: \.isWhitespace).map(String.init)
            record(words: split + arguments, use: use, depth: depth + 1)
            guard first.hasPrefix("/") || first.hasPrefix("~") else { return }
        }
        let program = Self.lastComponent(of: first)

        add(program, to: \.programs, use: use)
        for name in Self.packagesByProgram[program] ?? [] {
            add(name, to: \.programs, use: use)
        }
        if first.contains("/") {
            let path = Self.homeRelative(first)
            if !Self.sharedBinDirectories.contains(Self.directory(of: path)) {
                add(Self.directory(of: path), to: \.binDirectories, use: use)
            } else if program.hasPrefix("python") {
                add(path, to: \.pythons, use: use)
            }
        }
        for path in [first] + arguments where path.contains("/") {
            record(path: path, use: use)
        }

        if Self.shells.contains(program) {
            if let flag = arguments.firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.hasSuffix("c") }),
               flag + 1 < arguments.count {
                record(shell: arguments[flag + 1], use: use, depth: depth + 1)
            }
        } else if program.hasPrefix("python"),
                  let flag = arguments.firstIndex(of: "-m"), flag + 1 < arguments.count {
            let module = arguments[flag + 1].split(separator: ".").first.map(String.init) ?? ""
            add(PackageIdentity.normalizedName(module, manager: .pip), to: \.pythonPackages, use: use)
        } else if let runner = Self.runner(program: program, arguments: arguments) {
            for name in Self.packageArguments(runner.rest, isPython: runner.isPython) {
                if runner.isPython {
                    let bare = PythonRequirement.distributionName(from: Self.repositoryName(name) ?? name)
                    add(PackageIdentity.normalizedName(bare, manager: .pip), to: \.pythonPackages, use: use)
                } else {
                    add(Self.npmName(name), to: \.npmPackages, use: use)
                }
            }
        }
        if !Self.shells.contains(program), program != "echo", program != "printf" {
            recordInner(program: program, arguments: arguments, use: use, depth: depth)
        }
    }

    /// Tools that start another program given in their arguments, such as
    /// `op run -- npx x`, `bundle exec x`, `mcp-proxy uvx x` or `--stdio "npx x"`.
    private mutating func recordInner(program: String, arguments: [String], use: String, depth: Int) {
        if let dashes = arguments.firstIndex(of: "--"), dashes + 1 < arguments.count,
           !arguments[dashes + 1].hasPrefix("-") {
            record(words: Array(arguments[(dashes + 1)...]), use: use, depth: depth + 1)
        } else if let inner = arguments.firstIndex(where: { Self.runners.contains(Self.lastComponent(of: $0)) }) {
            record(words: Array(arguments[inner...]), use: use, depth: depth + 1)
        } else if Self.wrappers.contains(program) {
            let rest = Self.droppingOptions(arguments)
            if let verb = rest.first, ["exec", "run", "x"].contains(verb) {
                let words = Self.droppingOptions(Array(rest.dropFirst())).drop { $0 == "." || $0.first?.isNumber == true }
                record(words: Array(words), use: use, depth: depth + 1)
            }
        }
        for argument in arguments where argument.contains(" ") {
            let start = argument.split(separator: " ").first.map(String.init) ?? ""
            if Self.runners.contains(Self.lastComponent(of: start)) {
                record(shell: argument, use: use, depth: depth + 1)
            }
        }
    }

    /// Splits a shell line into its separate program calls. This is a rough
    /// reading: it only has to find program names, not run anything.
    private mutating func record(shell line: String, use: String, depth: Int = 0) {
        guard depth < 5 else { return }
        var words: [String] = []
        var word = ""
        var quote: Character?
        for character in line.prefix(8_000) {
            if let open = quote {
                if character == open { quote = nil } else { word.append(character) }
                continue
            }
            switch character {
            case "\"", "'":
                quote = character
            case ";", "|", "&", "\n", "(", ")", "`":
                if character == "(", word.hasSuffix("$") { word.removeLast() }
                if !word.isEmpty { words.append(word) }
                record(words: words, use: use, depth: depth)
                words = []
                word = ""
            case _ where character.isWhitespace:
                if !word.isEmpty { words.append(word) }
                word = ""
            default:
                word.append(character)
            }
        }
        if !word.isEmpty { words.append(word) }
        record(words: words, use: use, depth: depth)
    }

    /// Finds the package a full path belongs to from its folder names.
    private mutating func record(path: String, use: String) {
        let parts = path.split(separator: "/").map(String.init)
        for (index, part) in parts.enumerated() where index + 1 < parts.count {
            let next = parts[index + 1]
            let previous = index > 0 ? parts[index - 1] : ""
            switch part {
            case "Cellar", "Caskroom":
                add(next, to: \.programs, use: use)
            case "opt" where previous == "homebrew" || previous == "local":
                add(next, to: \.programs, use: use)
            case "node_modules":
                let scoped = next.hasPrefix("@") && index + 2 < parts.count
                add(scoped ? "\(next)/\(parts[index + 2])" : next, to: \.npmPackages, use: use)
            case "venvs" where previous == "pipx", "tools" where previous == "uv":
                add(PackageIdentity.normalizedName(next, manager: .pip), to: \.pythonPackages, use: use)
            default:
                if part.hasSuffix(".app") { add(part, to: \.appBundles, use: use) }
            }
        }
    }

    // MARK: - Reading words

    private static func lastComponent(of path: String) -> String {
        (path.split(separator: "/").last.map(String.init) ?? path).lowercased()
    }

    private static func directory(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]).lowercased() } ?? ""
    }

    /// The same path however the home folder is written: `~`, `$HOME` or in full.
    private static func homeRelative(_ path: String) -> String {
        for home in ["~/", "$HOME/", "${HOME}/"] where path.hasPrefix(home) {
            return "~/" + path.dropFirst(home.count).lowercased()
        }
        let parts = path.split(separator: "/", maxSplits: 2)
        guard path.hasPrefix("/Users/"), parts.count == 3 else { return path.lowercased() }
        return "~/" + parts[2].lowercased()
    }

    /// The program names a scoped npm package usually installs: `@playwright/mcp`
    /// gives `mcp` or `playwright-mcp`, and
    /// `@modelcontextprotocol/server-memory` gives `mcp-server-memory`.
    private static func scopedProgramNames(of name: String) -> [String] {
        let parts = name.split(separator: "/").map(String.init)
        guard name.hasPrefix("@"), parts.count == 2 else { return [] }
        return [parts[1], "\(parts[0].dropFirst())-\(parts[1])", "mcp-\(parts[1])"]
    }

    /// `git+https://host/me/tool.git@v1` -> `tool`; `nil` when it isn't an address.
    private static func repositoryName(_ specifier: String) -> String? {
        guard let scheme = specifier.range(of: "://") else { return nil }
        // `tool @ git+https://...` already says the name.
        if let at = specifier.range(of: " @ "), at.upperBound < scheme.lowerBound { return nil }
        let last = specifier[scheme.upperBound...].split(separator: "/").last.map(String.init) ?? ""
        let name = last.split(whereSeparator: { "@#?".contains($0) }).first.map(String.init) ?? ""
        return name.hasSuffix(".git") ? String(name.dropLast(4)) : name
    }

    /// The arguments from the first plain word on.
    private static func droppingOptions(_ arguments: [String]) -> [String] {
        var index = 0
        while index < arguments.count, arguments[index].hasPrefix("-") {
            index += pythonOptionsWithValue.contains(arguments[index]) || packageOptions.contains(arguments[index]) ? 2 : 1
        }
        return Array(arguments.dropFirst(index))
    }

    private static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        return word[..<equals].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// `npx`, `uvx` and friends: the arguments that name the package to run.
    private static func runner(program: String, arguments: [String]) -> (rest: [String], isPython: Bool)? {
        let first = arguments.first
        switch program {
        case "npx", "bunx", "pnpx":
            return (arguments, false)
        case "npm" where first == "exec" || first == "x", "pnpm" where first == "dlx",
             "yarn" where first == "dlx", "bun" where first == "x":
            return (Array(arguments.dropFirst()), false)
        case "uvx":
            return (arguments, true)
        case "pipx" where first == "run":
            return (Array(arguments.dropFirst()), true)
        case "uv":
            let rest = droppingOptions(arguments)
            return rest.starts(with: ["tool", "run"]) ? (Array(rest.dropFirst(2)), true) : nil
        default:
            return nil
        }
    }

    /// The first plain argument, plus any package named with an option.
    private static func packageArguments(_ arguments: [String], isPython: Bool) -> [String] {
        let optionsWithValue = isPython ? pythonOptionsWithValue : npmOptionsWithValue
        let packageOptions = isPython ? Self.packageOptions : Self.packageOptions.union(["-p"])
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if optionsWithValue.contains(argument) {
                index += 2
                continue
            }
            if packageOptions.contains(argument) {
                if index + 1 < arguments.count { result += arguments[index + 1].split(separator: ",").map(String.init) }
                index += 2
                continue
            }
            let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2, packageOptions.contains(parts[0]) {
                result += parts[1].split(separator: ",").map(String.init)
            } else if !argument.hasPrefix("-") {
                result.append(argument)
                return result
            }
            index += 1
        }
        return result
    }

    /// `@scope/name@1.2.3` and `name@latest` without the version.
    private static func npmName(_ specifier: String) -> String {
        guard let at = specifier.lastIndex(of: "@"), at != specifier.startIndex else { return specifier }
        return String(specifier[..<at])
    }

    // MARK: - Tables

    private static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash"]

    private static let launchers: Set<String> = [
        "env", "sudo", "exec", "command", "nohup", "time", "nice", "timeout", "xargs", "builtin",
        "if", "then", "else", "elif", "while", "until", "do", "!", "{",
    ]

    /// Launcher options that take the next word, which is not the program.
    private static let launcherOptionsWithValue: [String: Set<String>] = [
        "env": ["-u", "--unset", "-C", "--chdir", "-P"],
        "sudo": ["-u", "--user", "-g", "--group", "-C", "-D", "-h", "-p"],
        "exec": ["-a"], "timeout": ["-s", "--signal", "-k", "--kill-after"],
        "xargs": ["-I", "-J", "-n", "-P", "-L", "-R", "-S", "-s", "-E"], "nice": ["-n"],
    ]

    /// Programs that fetch and run a package. They mark a command line inside
    /// another program's arguments.
    private static let runners: Set<String> = ["npx", "bunx", "pnpx", "uvx", "pipx"]

    /// Programs that start another one with `exec`, `run` or `x`.
    private static let wrappers: Set<String> = [
        "bundle", "poetry", "pipenv", "uv", "pdm", "hatch", "rye", "mise", "fnm", "nvm", "asdf", "direnv", "pnpm",
    ]

    /// Options of `npx`, `uvx` and `pipx run` that name a package.
    private static let packageOptions: Set<String> = ["--package", "--from", "--with", "--spec"]

    private static let npmOptionsWithValue: Set<String> = [
        "--prefix", "--registry", "--cache", "--userconfig", "--loglevel", "-w", "--workspace", "-c", "--call",
    ]

    private static let pythonOptionsWithValue: Set<String> = [
        "-p", "--python", "-i", "--index-url", "--index", "--default-index", "--extra-index-url", "--find-links", "-f",
        "--with-requirements", "--with-editable", "--env-file", "--directory", "--project", "--cache-dir",
        "--config-file", "--constraints", "-c", "--overrides", "--prerelease", "--resolution", "--exclude-newer",
        "--refresh-package", "--upgrade-package", "-P", "--pip-args", "--using",
    ]

    /// Folders that programs from many places share, so a program started from
    /// one says nothing about a Python that is also there.
    private static let sharedBinDirectories: Set<String> = [
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "~/.local/bin", "~/bin",
    ]

    /// Programs whose package has another name.
    private static let packagesByProgram: [String: [String]] = [
        "uvx": ["uv"],
        "npx": ["node"], "npm": ["node"], "bunx": ["bun"], "pnpx": ["pnpm"],
        "cargo": ["rust", "rustup"], "java": ["openjdk"], "nu": ["nushell"],
        "gem": ["ruby"], "bundle": ["ruby", "bundler"],
        "docker": ["docker-desktop"],
        "claude": ["@anthropic-ai/claude-code", "claude-code"],
        "codex": ["@openai/codex"],
        "gemini": ["@google/gemini-cli", "gemini-cli"],
        "opencode": ["opencode-ai"],
        "rg": ["ripgrep"], "tsc": ["typescript"], "delta": ["git-delta"], "nvim": ["neovim"],
        "psql": ["libpq", "postgresql"], "magick": ["imagemagick"], "aws": ["awscli"],
        "gcloud": ["gcloud-cli", "google-cloud-sdk"], "op": ["1password-cli"],
    ]

    /// Packages that install each AI tool, keyed by the audit's raw values.
    private static let packagesByClient: [String: [String]] = [
        "claudeCode": ["@anthropic-ai/claude-code", "claude-code"],
        "claudeDesktop": ["claude"],
        "cursor": ["cursor"],
        "vscode": ["visual-studio-code"],
        "codex": ["@openai/codex", "codex"],
        "opencode": ["opencode-ai", "opencode"],
        "gemini": ["@google/gemini-cli", "gemini-cli"],
    ]
}
