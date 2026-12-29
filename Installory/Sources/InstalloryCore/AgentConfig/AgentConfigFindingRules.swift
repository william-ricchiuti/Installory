import Foundation

/// Turns collected servers, instruction files and permission profiles into
/// plain-English findings for people new to AI coding tools.
struct AgentConfigFindingRules {
    let homeDirectory: URL
    let binarySearchDirectories: [URL]
    let access: any DirectoryAccessProvider
    /// fnm, mise, asdf or similar is set up, so a program can be missing from
    /// the usual folders and still work.
    var hasVersionManager = false

    static let largeInstructionCharacterThreshold = 40_000

    // MARK: - MCP servers

    func mcpFindings(for servers: [MCPServerEntry]) -> [AgentConfigFinding] {
        var findings: [AgentConfigFinding] = []
        let byName = Dictionary(grouping: servers) { $0.name.lowercased() }

        for key in byName.keys.sorted() {
            let group = byName[key] ?? []
            let displayName = group.first?.name ?? key

            // 1. Same name, different definitions, where both can be active.
            let conflicting = Self.conflictingEntries(group)
            if !conflicting.isEmpty {
                let hosts = Set(conflicting.map(\.urlHost))
                let sameHost = conflicting.allSatisfy { $0.transport == .remote } && hosts.count == 1
                let lines = conflicting.prefix(12).map { "• \(Self.place(of: $0)): \(Self.summary(of: $0))" }
                    + (conflicting.count > 12 ? ["• …and \(conflicting.count - 12) more"] : [])
                    + (sameHost ? ["The part of the address after the site name is different."] : [])
                findings.append(AgentConfigFinding(
                    id: "mcpConflictingDefinitions:\(key)",
                    kind: .mcpConflictingDefinitions,
                    category: .mcpServers,
                    severity: .warning,
                    title: "“\(displayName)” is set up differently in different places",
                    explanation: """
                    The MCP server named “\(displayName)” doesn't start the same way everywhere it's configured:
                    \(lines.joined(separator: "\n"))
                    Depending on which app or project you're in, you may get a different version or even a \
                    different server under the same name, which can be confusing when something works in one \
                    place and not another.
                    """,
                    suggestedFix: "Make the settings match, or remove the copies you no longer use.",
                    affectedServers: conflicting,
                    affectedFiles: Self.uniqueFiles(conflicting.map(\.configFile))
                ))
            }

            // 2. Same server in several apps.
            let clients = Self.orderedUnique(group.map(\.client))
            if clients.count > 1 {
                let names = Self.list(clients.map(\.displayName))
                findings.append(AgentConfigFinding(
                    id: "mcpSharedAcrossApps:\(key)",
                    kind: .mcpSharedAcrossApps,
                    category: .mcpServers,
                    severity: .info,
                    title: "“\(displayName)” is installed in \(clients.count) apps",
                    explanation: """
                    \(names) each have their own copy of the “\(displayName)” MCP server (a plug-in that gives \
                    the AI extra tools). That's normal, but each app keeps its own settings: when you update, \
                    change a key, or remove it, remember to do it in every app.
                    """,
                    affectedServers: group,
                    affectedFiles: Self.uniqueFiles(group.map(\.configFile))
                ))
            }
        }

        // 3. Command not found.
        findings += commandNotFoundFindings(servers)

        // 4. Literal secrets.
        for server in servers {
            let secrets = (server.maskedEnv + server.maskedHeaders).filter(\.isLiteralSecret)
            guard !secrets.isEmpty || server.hasInlineSecret else { continue }
            var shown = secrets.map { "\($0.key) = \($0.maskedValue)" }
            if server.hasInlineSecret {
                shown.append(server.transport == .remote ? "a key inside the server address" : "a command-line argument")
            }
            let fix: String
            if let firstKey = secrets.first?.key {
                fix = """
                Keep the real value out of the file. Where the app supports it, store the key as an \
                environment variable and reference it instead, for example "\(firstKey)": "${\(firstKey)}".
                """
            } else {
                fix = """
                Take the key out of the \(server.transport == .remote ? "server address" : "command line"). \
                Most servers can read it from an environment variable or a header instead; check the server's \
                instructions.
                """
            }
            let sharedNote = server.scope.kind == .project
                ? " This file is inside a project folder, so if the project is shared with git the key may already be public — replace (rotate) the key with the service that issued it."
                : ""
            findings.append(AgentConfigFinding(
                id: "mcpLiteralSecret:\(server.id)",
                kind: .mcpLiteralSecret,
                category: .mcpServers,
                severity: .critical,
                title: "A password or API key is written directly in “\(server.name)”'s settings",
                explanation: """
                \(server.client.displayName)'s settings for “\(server.name)” contain what looks like a real \
                secret (shown here only partially): \(shown.joined(separator: ", ")). Anyone or anything that \
                can read \(Self.tildePath(server.configFile, home: homeDirectory)) — a backup, a screen share, another app, or a \
                git commit — can copy and use it.\(sharedNote)
                """,
                suggestedFix: fix,
                affectedServers: [server],
                affectedFiles: [server.configFile]
            ))
        }

        // 5. Remote servers, grouped by host.
        // Servers on this Mac (localhost) don't cross the internet, so they're skipped.
        let remote = servers.filter {
            $0.transport == .remote && $0.enabled && !Self.isLocalHost($0.urlHost)
        }
        let byHost = Dictionary(grouping: remote) { $0.urlHost ?? "an unknown address" }
        for host in byHost.keys.sorted() {
            let group = byHost[host] ?? []
            let uniqueNames = Self.orderedUnique(group.map { "“\($0.name)”" })
            let names = Self.list(uniqueNames)
            let single = uniqueNames.count == 1
            findings.append(AgentConfigFinding(
                id: "mcpRemoteServer:\(host)",
                kind: .mcpRemoteServer,
                category: .mcpServers,
                severity: .info,
                title: "Connects to \(host) over the internet",
                explanation: """
                \(names) \(single ? "is a remote server" : "are remote servers"): instead of \
                running on your Mac, \(single ? "it talks" : "they talk") to \(host). Parts of your \
                conversations and files the AI chooses to share may be sent there, so keep it only if you \
                trust whoever runs that service.
                """,
                affectedServers: group,
                affectedFiles: Self.uniqueFiles(group.map(\.configFile))
            ))
        }

        // 6. Disabled servers.
        for server in servers where !server.enabled {
            findings.append(AgentConfigFinding(
                id: "mcpDisabled:\(server.id)",
                kind: .mcpDisabled,
                category: .mcpServers,
                severity: .info,
                title: "“\(server.name)” is turned off in \(server.client.displayName)",
                explanation: """
                It's still listed in \(Self.tildePath(server.configFile, home: homeDirectory)) but won't run. You can delete it \
                to tidy up, or leave it if you plan to turn it back on.
                """,
                affectedServers: [server],
                affectedFiles: [server.configFile]
            ))
        }
        return findings
    }

    /// Entries of one server name that differ although both apply at once:
    /// the user's own entries, plus those of one project. Two projects that
    /// each have their own "db" don't get in each other's way, and neither do
    /// entries that are turned off.
    static func conflictingEntries(_ group: [MCPServerEntry]) -> [MCPServerEntry] {
        let active = group.filter(\.enabled)
        let user = active.filter { $0.scope.projectPath == nil }
        let projects = orderedUnique(active.compactMap(\.scope.projectPath))
        var ids: Set<String> = []
        for project in [nil] + projects.map(Optional.some) {
            let together = user + active.filter { project != nil && $0.scope.projectPath == project }
            if Set(together.map(\.definitionSignature)).count > 1 { ids.formUnion(together.map(\.id)) }
        }
        return active.filter { ids.contains($0.id) }
    }

    private func commandNotFoundFindings(_ servers: [MCPServerEntry]) -> [AgentConfigFinding] {
        var missingAbsolute: [String: [MCPServerEntry]] = [:]
        var missingBare: [String: [MCPServerEntry]] = [:]
        for server in servers where server.transport == .stdio && server.enabled {
            guard let command = server.command else { continue }
            switch resolve(command: command, for: server) {
            case .found, .unknown: continue
            case .missingPath(let path): missingAbsolute[path, default: []].append(server)
            case .missingBare(let name): missingBare[name, default: []].append(server)
            }
        }
        var findings: [AgentConfigFinding] = []
        for path in missingAbsolute.keys.sorted() {
            let group = missingAbsolute[path] ?? []
            let names = Self.list(Self.orderedUnique(group.map { "“\($0.name)”" }))
            findings.append(AgentConfigFinding(
                id: "mcpCommandNotFound:path:\(path)",
                kind: .mcpCommandNotFound,
                category: .mcpServers,
                severity: .warning,
                title: "The program for \(names) is missing",
                explanation: """
                The settings say to start \(path), but nothing exists at that location. The server will \
                fail to start until the program is reinstalled or the path in the settings is corrected. \
                (This often happens after a tool is upgraded or moved.)
                """,
                suggestedFix: "Reinstall the server, or update the path in its settings, then restart the app.",
                affectedServers: group,
                affectedFiles: Self.uniqueFiles(group.map(\.configFile))
            ))
        }
        for name in missingBare.keys.sorted() {
            let group = missingBare[name] ?? []
            let uniqueNames = Self.orderedUnique(group.map { "“\($0.name)”" })
            let names = Self.list(uniqueNames)
            findings.append(AgentConfigFinding(
                id: "mcpCommandNotFound:bare:\(name)",
                kind: .mcpCommandNotFound,
                category: .mcpServers,
                severity: hasVersionManager ? .info : .warning,
                title: "Couldn't find “\(name)”; \(names) may fail to start",
                explanation: """
                \(names) \(uniqueNames.count == 1 ? "needs" : "need") a program called “\(name)”. Installory \
                looked in the usual places programs are installed (such as Homebrew, /usr/local/bin, \
                ~/.local/bin and the folders of common version managers) and didn't find it, so the server may fail to start. \
                If it already works for you, the program is probably installed somewhere Installory can't \
                see and you can ignore this.
                """,
                suggestedFix: Self.installHint(for: name),
                affectedServers: group,
                affectedFiles: Self.uniqueFiles(group.map(\.configFile))
            ))
        }
        return findings
    }

    enum CommandResolution: Equatable {
        case found
        case unknown
        case missingPath(String)
        case missingBare(String)
    }

    func resolve(command rawCommand: String, for server: MCPServerEntry) -> CommandResolution {
        var command = rawCommand.trimmingCharacters(in: .whitespaces)
        guard !command.isEmpty else { return .unknown }
        // A whole command line in `command` ("npx -y pkg"): judge the first word,
        // unless the full string is itself an existing path with spaces.
        if command.contains(" ") {
            if command.hasPrefix("/") || command.hasPrefix("~"),
               access.fileExists(at: expand(command)) {
                return .found
            }
            command = String(command.split(separator: " ").first ?? "")
        }
        // Variable references (e.g. ${workspaceFolder}/bin/x) can't be judged.
        if command.contains("$") || command.contains("{") { return .unknown }
        if command.hasPrefix("/") || command.hasPrefix("~/") {
            let url = expand(command)
            return access.fileExists(at: url) ? .found : .missingPath(url.path)
        }
        if command.contains("/") {
            // A relative program starts from `cwd` when the settings name one.
            guard let base = workingDirectory(of: server) else { return .unknown }
            let url = base.appendingPathComponent(command).standardizedFileURL
            return access.fileExists(at: url) ? .found : .missingPath(url.path)
        }
        for directory in binarySearchDirectories {
            if access.fileExists(at: directory.appendingPathComponent(command)) { return .found }
        }
        return .missingBare(command)
    }

    /// The folder a server starts in, or nil when the settings leave it open.
    private func workingDirectory(of server: MCPServerEntry) -> URL? {
        let project = server.scope.projectPath
        guard var folder = server.workingDirectory, !folder.isEmpty else { return project }
        if let project { folder = folder.replacingOccurrences(of: "${workspaceFolder}", with: project.path) }
        guard !folder.contains("$"), !folder.contains("{") else { return nil }
        if folder.hasPrefix("/") || folder.hasPrefix("~/") { return expand(folder) }
        return project?.appendingPathComponent(folder)
    }

    private func expand(_ path: String) -> URL {
        if path.hasPrefix("~/") {
            return homeDirectory.appendingPathComponent(String(path.dropFirst(2))).standardizedFileURL
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private static func installHint(for command: String) -> String {
        switch command {
        case "npx", "node", "npm":
            "“\(command)” comes with Node.js. Install Node.js (for example from nodejs.org or with Homebrew: brew install node), then restart the app."
        case "uvx", "uv":
            "“\(command)” comes with uv, a Python tool runner. Install it (for example with Homebrew: brew install uv), then restart the app."
        case "bunx", "bun":
            "“\(command)” comes with Bun. Install it from bun.sh, then restart the app."
        case "docker":
            "“docker” comes with Docker Desktop. Install and open Docker Desktop, then restart the app."
        case "python", "python3", "pip", "pip3":
            "Install Python (for example with Homebrew: brew install python), then restart the app."
        case "deno":
            "Install Deno from deno.com, then restart the app."
        default:
            "Install the program that provides “\(command)”, or replace it in the settings with the program's full path."
        }
    }

    // MARK: - Unreadable config files

    func unreadableFindings(
        _ files: [UnreadableConfigFile], maximumBytes: Int, areInstructions: Bool = false
    ) -> [AgentConfigFinding] {
        files.map { file in
            let content = areInstructions ? "instructions" : "servers and settings"
            let isTOML = file.path.pathExtension.lowercased() == "toml"
            let explanation: String
            let fix: String
            switch file.reason {
            case .unreadable where file.leadsToPersonalFolder:
                explanation = """
                This is a link into Documents or another personal folder. Installory leaves those folders alone, so \
                what's behind the link wasn't checked.
                """
                fix = "To include it, allow the folder it's kept in, or keep it outside your personal folders."
            case .tooLarge:
                explanation = """
                This file is bigger than Installory reads (\(Self.megabytes(maximumBytes))), so the \(content) \
                inside it weren't checked.
                """
                fix = "Nothing is necessarily wrong; just keep in mind this file wasn't reviewed."
            case .unreadable:
                explanation = """
                Installory couldn't open this file, so the \(content) inside it weren't checked. \
                This usually means Installory hasn't been given access to that folder.
                """
                fix = "To include it, grant Installory access to the folder that contains it."
            case .invalidFormat where areInstructions:
                explanation = """
                This instruction file isn't saved as plain text (UTF-8), so Installory couldn't check it. Your \
                AI tools may not be able to read it either.
                """
                fix = "Open the file in a text editor and save it again as UTF-8."
            case .invalidFormat where isTOML:
                explanation = """
                Some lines in this settings file couldn't be understood, so settings or keys on them weren't \
                checked. If the app that owns the file also can't read them, it may ignore the whole file. A \
                missing quote or bracket is the most common cause.
                """
                fix = "Open the file in a code editor that highlights TOML mistakes and check the line it points to."
            case .invalidFormat:
                explanation = """
                This settings file couldn't be understood — it isn't valid JSON (or text). The app that owns \
                it probably can't read it either, so the servers or settings in it may silently not work. A \
                missing comma, quote or bracket is the most common cause.
                """
                fix = "Open the file in a code editor that highlights JSON mistakes and fix the error it points to."
            }
            return AgentConfigFinding(
                id: "configFileUnreadable:\(file.path.path)",
                kind: .configFileUnreadable,
                category: .configFiles,
                severity: .warning,
                title: "\(file.leadsToPersonalFolder ? "Didn't check" : "Couldn't read") \(Self.tildePath(file.path, home: homeDirectory))",
                explanation: explanation,
                suggestedFix: fix,
                affectedFiles: [file.path]
            )
        }
    }

    // MARK: - Instruction files

    func instructionFindings(_ files: [InstructionFile], projectRoots: [URL]) -> [AgentConfigFinding] {
        var findings: [AgentConfigFinding] = []

        for file in files {
            let shownPath = Self.tildePath(file.path, home: homeDirectory)
            if file.isBrokenSymlink {
                let target = file.symlinkTarget.map { " It points to \(Self.tildePath($0, home: homeDirectory)), which doesn't exist." } ?? ""
                findings.append(AgentConfigFinding(
                    id: "brokenInstructionSymlink:\(file.path.path)",
                    kind: .brokenInstructionSymlink,
                    category: .instructions,
                    severity: .warning,
                    title: "\(file.path.lastPathComponent) is a broken shortcut",
                    explanation: """
                    \(shownPath) is a symbolic link (a shortcut to another file), but the file it points to is \
                    gone.\(target) \(file.tool.displayName) will behave as if you had no instructions here.
                    """,
                    suggestedFix: "Recreate the file it points to, or replace the shortcut with a regular file.",
                    affectedFiles: [file.path]
                ))
                continue
            }

            let isLarge: Bool
            if let characters = file.characterCount {
                isLarge = characters > Self.largeInstructionCharacterThreshold
            } else if let bytes = file.byteSize {
                // Unread because of size: UTF-8 has at most 4 bytes per character.
                isLarge = bytes > Int64(Self.largeInstructionCharacterThreshold * 4)
            } else {
                isLarge = false
            }
            if isLarge {
                let size = file.characterCount.map { "\(Self.formatted($0)) characters" }
                    ?? file.byteSize.map { "\(Self.formatted(Int($0))) bytes" } ?? "very large"
                findings.append(AgentConfigFinding(
                    id: "instructionFileTooLarge:\(file.path.path)",
                    kind: .instructionFileTooLarge,
                    category: .instructions,
                    severity: .warning,
                    title: "\(file.path.lastPathComponent) is very large (\(size))",
                    explanation: """
                    \(shownPath) is loaded into \(file.kind == .cursorRule ? "conversations" : "every conversation") \
                    with \(file.tool.displayName)\(file.kind == .cursorRule ? " (all of them, unless the rule is limited to certain files)" : ""). A long \
                    instruction file uses up the AI's limited memory (its “context”) before you've typed \
                    anything, which can make it slower, more expensive and more likely to forget or ignore \
                    instructions.
                    """,
                    suggestedFix: "Trim it to the rules that matter most (aim for well under 40,000 characters) and move reference material into separate files the AI can open when needed.",
                    affectedFiles: [file.path]
                ))
            }

            if file.kind == .cursorRulesLegacy {
                findings.append(AgentConfigFinding(
                    id: "legacyCursorRules:\(file.path.path)",
                    kind: .legacyCursorRules,
                    category: .instructions,
                    severity: .info,
                    title: "This project uses the older .cursorrules file",
                    explanation: """
                    \(shownPath) is Cursor's original rules file. Cursor still reads it for now, but newer \
                    versions prefer rule files inside a .cursor/rules folder, which can be split by topic and \
                    applied only where they're relevant.
                    """,
                    suggestedFix: "When convenient, move the contents into a file such as .cursor/rules/project.mdc and delete .cursorrules.",
                    affectedFiles: [file.path]
                ))
            }
        }

        findings += agentsMdFindings(files, projectRoots: projectRoots)
        return findings
    }

    private func agentsMdFindings(_ files: [InstructionFile], projectRoots: [URL]) -> [AgentConfigFinding] {
        var findings: [AgentConfigFinding] = []
        for project in projectRoots.map(\.standardizedFileURL) {
            let projectFiles = files.filter { $0.scope.projectPath == project && !$0.isBrokenSymlink }
            guard let agents = projectFiles.first(where: { $0.kind == .agentsMd }) else { continue }
            let agentsPaths: Set<String> = [
                agents.path.standardizedFileURL.path,
                access.resolvingSymlinks(at: agents.path).standardizedFileURL.path,
            ]
            let claudeFiles = projectFiles.filter { [.claudeMd, .claudeLocalMd].contains($0.kind) }

            // AGENTS.md that is itself a shortcut to a Claude file is already read.
            if let target = agents.symlinkTarget,
               claudeFiles.contains(where: { access.resolvingSymlinks(at: $0.path).standardizedFileURL.path == target.path }) {
                continue
            }

            let covered = claudeFiles.contains { claude in
                if let target = claude.symlinkTarget, agentsPaths.contains(target.path) { return true }
                return claude.imports.contains { path in
                    let resolved = InstructionFileCollector.resolveImport(path, from: claude.path, homeDirectory: homeDirectory)
                    return agentsPaths.contains(resolved.path)
                        || agentsPaths.contains(access.resolvingSymlinks(at: resolved).standardizedFileURL.path)
                }
            }
            guard !covered else { continue }

            // Claude Code (2.1.277 and later) reads AGENTS.md itself when the
            // project has no CLAUDE.md, .claude/CLAUDE.md or CLAUDE.local.md
            // (code.claude.com/docs/en/memory). Only a project that has one of
            // those, without importing AGENTS.md, leaves AGENTS.md unread.
            guard let claudeFile = claudeFiles.first(where: { $0.kind == .claudeMd }) ?? claudeFiles.first else {
                continue
            }
            let projectName = project.lastPathComponent
            let claudeName: String
            if claudeFile.kind == .claudeLocalMd {
                claudeName = "CLAUDE.local.md"
            } else if claudeFile.path.path.hasSuffix(".claude/CLAUDE.md") {
                claudeName = ".claude/CLAUDE.md"
            } else {
                claudeName = "CLAUDE.md"
            }
            let importLine = claudeName == ".claude/CLAUDE.md" ? "@../AGENTS.md" : "@AGENTS.md"
            let explanation = """
            “\(projectName)” has an AGENTS.md file with instructions for AI agents. Codex, opencode, \
            Cursor and others read it. Claude Code reads AGENTS.md only when a project has no CLAUDE.md; \
            this project has \(claudeName), which doesn't include AGENTS.md, so Claude Code isn't \
            following those instructions.
            """
            let fix = "Add a line `\(importLine)` to \(claudeName). Claude Code will then load AGENTS.md too."
            findings.append(AgentConfigFinding(
                id: "agentsMdNotReadByClaude:\(project.path)",
                kind: .agentsMdNotReadByClaude,
                category: .instructions,
                severity: .info,
                title: "Claude Code doesn't read this project's AGENTS.md",
                explanation: explanation,
                suggestedFix: fix,
                affectedFiles: [agents.path] + claudeFiles.map(\.path)
            ))
        }
        return findings
    }

    // MARK: - Permissions

    /// Keys written in settings files outside MCP servers and `env`.
    func settingsSecretFindings(_ secrets: [SettingsSecret]) -> [AgentConfigFinding] {
        Dictionary(grouping: secrets, by: \.file).sorted { $0.key.path < $1.key.path }.map { file, secrets in
            let shown = secrets.map { "\($0.value.key) = \($0.value.maskedValue)" }.joined(separator: ", ")
            return AgentConfigFinding(
                id: "settingsLiteralSecret:other:\(file.path)",
                kind: .settingsLiteralSecret,
                category: .configFiles,
                severity: .critical,
                title: "A password or API key is written directly in \(UntrustedText.singleLine(file.lastPathComponent))",
                explanation: """
                \(Self.tildePath(file, home: homeDirectory)) contains what looks like a real secret (shown here \
                only partially): \(shown). Anyone or anything that can read the file — a backup, a screen \
                share, or a git commit — can copy and use it.
                """,
                suggestedFix: "Keep the key in an environment variable and have the file refer to it by name; the tool's settings guide shows how. If the file was ever committed to git, replace (rotate) the key.",
                affectedFiles: [file],
                settingsSecrets: secrets
            )
        }
    }

    func permissionFindings(_ profiles: [PermissionProfile]) -> [AgentConfigFinding] {
        var findings: [AgentConfigFinding] = []
        // Deny and ask rules win over allow rules, whichever file they're in.
        let userOverrides = profiles.first { $0.tool == .claudeCode && $0.scope.kind == .user }
            .map { $0.deny + $0.ask } ?? []
        let isBypassOff = profiles.contains { $0.scope.kind == .user && $0.bypassPermissionsDisabled }
        for profile in profiles {
            let file = profile.configFile
            let shownPath = Self.tildePath(file, home: homeDirectory)
            let whereText = profile.scope.kind == .user
                ? "for all your projects"
                : "in “\(profile.scope.projectPath.map { UntrustedText.singleLine($0.lastPathComponent) } ?? "this project")”"

            switch profile.tool {
            case .claudeCode:
                let wantsBypass = profile.defaultMode?.lowercased() == "bypasspermissions"
                    && !profile.bypassPermissionsDisabled && !isBypassOff
                if wantsBypass, profile.scope.kind != .user {
                    // "The value doesn't take effect" in either project file
                    // (code.claude.com/docs/en/permission-modes, checked 2026-12-25).
                    findings.append(AgentConfigFinding(
                        id: "bypassPermissions:\(file.path)",
                        kind: .bypassPermissions,
                        category: .permissions,
                        severity: .info,
                        title: "A project asks for “bypass permissions” mode",
                        explanation: """
                        \(shownPath) asks Claude Code to run everything without asking \(whereText). Current \
                        versions of Claude Code ignore this setting in a project's files, but older ones may \
                        follow it.
                        """,
                        suggestedFix: "Remove \"defaultMode\": \"bypassPermissions\" from the file, and keep Claude Code up to date.",
                        affectedFiles: [file]
                    ))
                } else if wantsBypass {
                    findings.append(AgentConfigFinding(
                        id: "bypassPermissions:\(file.path)",
                        kind: .bypassPermissions,
                        category: .permissions,
                        severity: .critical,
                        title: "Your agent can run any command without asking",
                        explanation: """
                        \(shownPath) turns on “bypass permissions” mode \(whereText). Claude Code will edit and \
                        delete files, run terminal commands and fetch web pages without ever stopping to ask \
                        you. One mistake — or a malicious instruction hidden in a web page or file it reads — \
                        could delete your work or leak private data before you notice.
                        """,
                        suggestedFix: """
                        Remove "defaultMode": "bypassPermissions" from the file, or change it to "default", \
                        which asks before editing files or running commands. ("acceptEdits" asks less: it changes \
                        files without asking, and also runs rm, mv and a few other file commands in the project.)
                        """,
                        affectedFiles: [file]
                    ))
                }
                // Not read from a project's shared settings file.
                if profile.skipDangerousModePermissionPrompt == true, profile.scope.kind != .project {
                    findings.append(AgentConfigFinding(
                        id: "dangerousModePromptSkipped:\(file.path)",
                        kind: .dangerousModePromptSkipped,
                        category: .permissions,
                        severity: .warning,
                        title: "The warning before “skip permissions” mode is turned off",
                        explanation: """
                        \(shownPath) hides the confirmation Claude Code normally shows before entering a mode \
                        where it runs everything without asking. That makes it easy to switch it on by habit.
                        """,
                        suggestedFix: "Remove \"skipDangerousModePermissionPrompt\": true from the file.",
                        affectedFiles: [file]
                    ))
                }
                let overrides = Set((profile.deny + profile.ask + userOverrides).map(BroadRuleClassifier.normalized))
                for rule in profile.allow {
                    guard let explanation = Self.broadRuleExplanation(rule) else { continue }
                    let toolName = String(rule.prefix { $0 != "(" })
                    guard overrides.isDisjoint(with: [BroadRuleClassifier.normalized(rule), toolName]) else { continue }
                    let shownRule = UntrustedText.singleLine(rule, limit: UntrustedText.nameLimit)
                    findings.append(AgentConfigFinding(
                        id: "broadAllowRule:\(file.path):\(rule)",
                        kind: .broadAllowRule,
                        category: .permissions,
                        severity: .warning,
                        title: "Broad permission: \(shownRule)",
                        explanation: """
                        \(shownPath) pre-approves \(shownRule) \(whereText). \(explanation)
                        """,
                        suggestedFix: "Remove this rule from the \"allow\" list, or replace it with narrower rules for the exact commands you use (for example Bash(npm run test:*)).",
                        affectedFiles: [file]
                    ))
                }
                if profile.scope.kind == .local, !profile.allow.isEmpty {
                    let count = profile.allow.count
                    findings.append(AgentConfigFinding(
                        id: "rememberedApprovals:\(file.path)",
                        kind: .rememberedApprovals,
                        category: .permissions,
                        severity: .info,
                        title: "\(count) \(count == 1 ? "command" : "commands") you approved with “don't ask again”",
                        explanation: """
                        Each time you chose “Yes, and don't ask again” in Claude Code \(whereText), the \
                        approval was saved in \(shownPath). These add up over time; it's worth skimming the \
                        list now and then and removing anything you wouldn't approve today.
                        """,
                        suggestedFix: "Open the file and delete entries from the \"allow\" list you no longer want auto-approved.",
                        affectedFiles: [file]
                    ))
                }
                if !profile.disableAllHooks { findings += hookFindings(profile, shownPath: shownPath) }
                if profile.enableAllProjectMcpServers == true {
                    findings.append(AgentConfigFinding(
                        id: "allProjectMcpServersEnabled:\(file.path)",
                        kind: .allProjectMcpServersEnabled,
                        category: .permissions,
                        severity: .warning,
                        title: profile.scope.kind == .user
                            ? "Projects can start their own MCP servers without asking"
                            : "This project can start its own MCP servers without asking",
                        explanation: profile.scope.kind == .user ? """
                        \(shownPath) sets enableAllProjectMcpServers to true \(whereText). Any project you open \
                        — including one you just downloaded — can list MCP servers in its .mcp.json and Claude \
                        Code will start them automatically, which means running programs chosen by whoever \
                        wrote that project.
                        """ : """
                        \(shownPath) sets enableAllProjectMcpServers to true \(whereText). Once you've said you \
                        trust this folder, Claude Code starts every MCP server listed in the project's .mcp.json, \
                        including ones added later, without asking about each one.
                        """,
                        suggestedFix: "Remove \"enableAllProjectMcpServers\": true so Claude Code asks before starting a project's servers.",
                        affectedFiles: [file]
                    ))
                }
                let secrets = profile.maskedEnv.filter(\.isLiteralSecret)
                if !secrets.isEmpty {
                    let shown = secrets.map { "\($0.key) = \($0.maskedValue)" }.joined(separator: ", ")
                    findings.append(AgentConfigFinding(
                        id: "settingsLiteralSecret:\(file.path)",
                        kind: .settingsLiteralSecret,
                        category: .permissions,
                        severity: .critical,
                        title: "A password or API key is written directly in \(file.lastPathComponent)",
                        explanation: """
                        The "env" section of \(shownPath) contains what looks like a real secret (shown here \
                        only partially): \(shown). Anyone or anything that can read the file — a backup, a \
                        screen share, or a git commit — can copy and use it.
                        """,
                        suggestedFix: "Move the value into your shell profile or a password manager and remove it from this file. If the file was ever committed to git, replace (rotate) the key.",
                        affectedFiles: [file]
                    ))
                }

            case .codex:
                findings += hookFindings(profile, shownPath: shownPath)
                let approval = profile.approvalPolicy?.lowercased()
                let sandbox = profile.sandboxMode?.lowercased()
                if sandbox == "danger-full-access" {
                    let neverAsks = approval == "never"
                    let setting = profile.defaultPermissions?.lowercased() == ":danger-full-access"
                        ? #"default_permissions = ":danger-full-access""#
                        : #"sandbox_mode = "danger-full-access""#
                    findings.append(AgentConfigFinding(
                        id: "codexFullAccess:\(file.path)",
                        kind: .codexFullAccess,
                        category: .permissions,
                        severity: neverAsks ? .critical : .warning,
                        title: neverAsks
                            ? "Your agent can run any command without asking"
                            : "Codex runs without its safety sandbox",
                        explanation: neverAsks
                            ? """
                            \(shownPath) sets Codex to never ask for approval (approval_policy) and \
                            turns off its sandbox (\(setting)). Codex can change or \
                            delete any file and use the internet without checking with you first.
                            """
                            : """
                            \(shownPath) turns off Codex's sandbox (\(setting)), the \
                            protection that normally keeps it inside your project folder and off the network. \
                            It will still ask before some actions, but anything it runs can reach your whole Mac.
                            """,
                        suggestedFix: "Use \(setting.hasPrefix("default") ? "default_permissions = \":workspace\"" : "sandbox_mode = \"workspace-write\"") and approval_policy = \"on-request\" unless you have a specific reason not to.",
                        affectedFiles: [file]
                    ))
                }
            }
        }
        return findings
    }

    private func hookFindings(_ profile: PermissionProfile, shownPath: String) -> [AgentConfigFinding] {
        let maximumListed = 20
        let all = profile.hooks.flatMap { hook in
            hook.commands.map { command in
                "• \(Self.eventDescription(hook.event))\(hook.matcher.map { " (\($0))" } ?? ""): "
                    + UntrustedText.singleLine(command, limit: UntrustedText.commandLimit)
            }
        }
        guard !all.isEmpty else { return [] }
        let lines = all.prefix(maximumListed)
            + (all.count > maximumListed ? ["• …and \(all.count - maximumListed) more"] : [])
        return [AgentConfigFinding(
            id: "hooksConfigured:\(profile.configFile.path)",
            kind: .hooksConfigured,
            category: .permissions,
            severity: .info,
            title: "\(all.count) \(all.count == 1 ? "command runs" : "commands run") automatically",
            explanation: """
            \(shownPath) sets up \(profile.tool == .codex ? "a program Codex" : "“hooks”: commands Claude Code") \
            runs on its own when certain things happen, without asking you each time:
            \(lines.joined(separator: "\n"))
            Make sure you recognize \(all.count == 1 ? "it" : "each one").
            """,
            affectedFiles: [profile.configFile]
        )]
    }

    /// Returns a beginner-friendly explanation when an allow rule is broad.
    static func broadRuleExplanation(_ rule: String) -> String? {
        BroadRuleClassifier.explanation(for: rule)
    }

    static func eventDescription(_ event: String) -> String {
        switch event {
        case "PreToolUse": "Before the agent uses a tool"
        case "PostToolUse": "After the agent uses a tool"
        case "UserPromptSubmit": "When you send a message"
        case "SessionStart": "When a session starts"
        case "SessionEnd": "When a session ends"
        case "Stop": "When the agent finishes responding"
        case "SubagentStop": "When a helper agent finishes"
        case "Notification": "When the agent sends a notification"
        case "PreCompact": "Before the conversation is compacted"
        default: event
        }
    }

    // MARK: - Formatting helpers

    static func place(of server: MCPServerEntry) -> String {
        switch server.scope.kind {
        case .user: "\(server.client.displayName), all projects"
        case .project: "\(server.client.displayName), project “\(UntrustedText.singleLine(server.scope.projectPath?.lastPathComponent ?? ""))”"
        case .local: "\(server.client.displayName), project “\(UntrustedText.singleLine(server.scope.projectPath?.lastPathComponent ?? ""))” (private to you)"
        }
    }

    static func summary(of server: MCPServerEntry) -> String {
        switch server.transport {
        case .stdio:
            UntrustedText.singleLine(SecretRedaction.hidingMaskedPrefixes(
                ([server.command ?? "(no command)"] + server.args).joined(separator: " ")
            ), limit: UntrustedText.commandLimit)
        case .remote:
            "remote server at \(server.urlHost ?? "an unknown address")"
        }
    }

    static func isLocalHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        let name = host.hasPrefix("[") ? host : String(host.split(separator: ":").first ?? "")
        return ["localhost", "127.0.0.1", "0.0.0.0", "[::1]"].contains(name)
            || host.hasPrefix("[::1]")
            || name.hasSuffix(".localhost")
    }

    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        case 2: "\(items[0]) and \(items[1])"
        default: items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        }
    }

    static func orderedUnique<T: Hashable>(_ items: [T]) -> [T] {
        var seen: Set<T> = []
        return items.filter { seen.insert($0).inserted }
    }

    static func uniqueFiles(_ files: [URL]) -> [URL] {
        var seen: Set<String> = []
        return files.filter { seen.insert($0.path).inserted }
    }

    static func tildePath(_ url: URL, home: URL) -> String {
        let path = UntrustedText.singleLine(url.standardizedFileURL.path)
        let homePath = home.standardizedFileURL.path
        if path == homePath { return "~" }
        if path.hasPrefix(homePath + "/") { return "~" + path.dropFirst(homePath.count) }
        return path
    }

    static func formatted(_ number: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        return formatter.string(from: NSNumber(value: number)) ?? String(number)
    }

    static func megabytes(_ bytes: Int) -> String {
        let value = Double(bytes) / 1_048_576
        return value == value.rounded() ? "\(Int(value)) MB" : String(format: "%.1f MB", value)
    }
}
