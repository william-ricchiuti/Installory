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
    /// `bin` folders of Pythons and environments that are started by full path.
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
            let use = "Your MCP server \u{201C}\(server.name)\u{201D} in \(server.client.displayName) uses it"
            // Some people write "npx -y" as the command. A full path may hold
            // spaces of its own, so it stays whole.
            let words = command.hasPrefix("/")
                ? [command]
                : command.split(whereSeparator: \.isWhitespace).map(String.init)
            record(words: words + server.args, use: use)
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
            // `@playwright/mcp` and similar are often started by their last part.
            return name.hasPrefix("@") ? name.split(separator: "/").last.flatMap { programs[String($0)] } : nil
        case .pip, .pipx, .uv:
            if let use = pythonPackages[PackageIdentity.normalizedName(name, manager: .pip)] ?? programs[name] {
                return use
            }
            if package.manager == .pip {
                return package.qualifier.flatMap { binDirectories[Self.directory(of: $0)] }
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
        while let first = words.first,
              Self.isAssignment(first) || Self.launchers.contains(Self.lastComponent(of: first)) {
            words.removeFirst()
            while let option = words.first,
                  option.hasPrefix("-") || option == "{}" || option.first?.isNumber == true {
                words.removeFirst()
            }
        }
        guard let first = words.first else { return }
        let arguments = Array(words.dropFirst())
        let program = Self.lastComponent(of: first)

        add(program, to: \.programs, use: use)
        for name in Self.packagesByProgram[program] ?? [] {
            add(name, to: \.programs, use: use)
        }
        if first.hasPrefix("/") {
            add(Self.directory(of: first), to: \.binDirectories, use: use)
        }
        for path in [first] + arguments where path.hasPrefix("/") {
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
            for name in Self.packageArguments(runner.rest) {
                if runner.isPython {
                    let bare = PythonRequirement.distributionName(from: name)
                    add(PackageIdentity.normalizedName(bare, manager: .pip), to: \.pythonPackages, use: use)
                } else {
                    add(Self.npmName(name), to: \.npmPackages, use: use)
                }
            }
        }
    }

    /// Splits a shell line into its separate program calls. This is a rough
    /// reading: it only has to find program names, not run anything.
    private mutating func record(shell line: String, use: String, depth: Int = 0) {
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
        case "uv" where first == "tool" && arguments.dropFirst().first == "run":
            return (Array(arguments.dropFirst(2)), true)
        default:
            return nil
        }
    }

    /// The first plain argument, plus any package named with an option.
    private static func packageArguments(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if ["-p", "--package", "--from", "--with", "--python"].contains(argument) {
                if argument != "--python", index + 1 < arguments.count { result.append(arguments[index + 1]) }
                index += 2
                continue
            }
            if argument.hasPrefix("--package=") || argument.hasPrefix("--from=") {
                result.append(String(argument.drop { $0 != "=" }.dropFirst()))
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
