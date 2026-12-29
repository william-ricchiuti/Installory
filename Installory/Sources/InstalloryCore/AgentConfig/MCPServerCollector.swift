import Foundation

/// Reads MCP server declarations from every supported AI app's config files.
///
/// Only the keys that describe MCP servers are plucked from each file. In
/// particular `~/.claude.json` also stores sign-in and session data; this
/// collector reads only `mcpServers`, `projects.<path>.mcpServers`,
/// `projects.<path>.disabledMcpServers` and
/// `projects.<path>.disabledMcpjsonServers` from it and keeps nothing else.
struct MCPServerCollector {
    let homeDirectory: URL
    let projectRoots: [URL]
    let limits: AgentConfigAuditor.Limits

    func collect(
        reader: inout AgentConfigFileReader,
        codexConfig: (url: URL, root: [String: TOMLValue])?,
        settingsSecrets: inout [SettingsSecret]
    ) -> [MCPServerEntry] {
        var entries: [MCPServerEntry] = []

        // Claude Code: ~/.claude.json (user + local scopes).
        let claudeState = homeDirectory.appendingPathComponent(".claude.json")
        var disabledProjectJSON: [String: Set<String>] = [:]
        // A server listed as disabled in any settings file is off.
        let disabledEverywhere = disabledMcpJSONServers(
            in: homeDirectory.appendingPathComponent(".claude/settings.json"), reader: &reader
        )
        if let object = reader.readJSONObject(claudeState, maximumBytes: limits.maximumClaudeStateBytes) {
            let plucked = Self.pluckClaudeState(object)
            entries += servers(
                from: plucked.userServers,
                client: .claudeCode,
                scope: .user,
                file: claudeState
            )
            for project in plucked.projects.sorted(by: { $0.path < $1.path }) {
                let projectURL = URL(fileURLWithPath: project.path)
                disabledProjectJSON[projectURL.standardizedFileURL.path] = project.disabledMcpJSONServers
                    .union(project.disabledServers)
                entries += servers(
                    from: project.servers,
                    client: .claudeCode,
                    scope: .local(projectURL),
                    file: claudeState,
                    disabledNames: project.disabledServers
                )
            }
        }

        // Claude Desktop.
        let desktop = homeDirectory.appendingPathComponent(
            "Library/Application Support/Claude/claude_desktop_config.json"
        )
        entries += jsonServers(at: desktop, key: "mcpServers", client: .claudeDesktop, scope: .user, reader: &reader, settingsSecrets: &settingsSecrets)

        // Cursor.
        entries += jsonServers(
            at: homeDirectory.appendingPathComponent(".cursor/mcp.json"),
            key: "mcpServers", client: .cursor, scope: .user, reader: &reader, settingsSecrets: &settingsSecrets
        )

        // VS Code.
        entries += jsonServers(
            at: homeDirectory.appendingPathComponent("Library/Application Support/Code/User/mcp.json"),
            key: "servers", client: .vscode, scope: .user, reader: &reader, settingsSecrets: &settingsSecrets
        )

        // Gemini CLI and Windsurf.
        entries += jsonServers(
            at: homeDirectory.appendingPathComponent(".gemini/settings.json"),
            key: "mcpServers", client: .gemini, scope: .user, reader: &reader, settingsSecrets: &settingsSecrets
        )
        entries += jsonServers(
            at: homeDirectory.appendingPathComponent(".codeium/windsurf/mcp_config.json"),
            key: "mcpServers", client: .windsurf, scope: .user, reader: &reader, settingsSecrets: &settingsSecrets
        )

        // Codex.
        if let codexConfig {
            entries += codexServers(codexConfig, scope: .user, settingsSecrets: &settingsSecrets)
        }

        // opencode (user).
        for name in ["opencode.json", "opencode.jsonc"] {
            let url = homeDirectory.appendingPathComponent(".config/opencode/\(name)")
            entries += jsonServers(at: url, key: "mcp", client: .opencode, scope: .user, reader: &reader, settingsSecrets: &settingsSecrets)
        }

        // Project-level files.
        for project in projectRoots {
            let standardized = project.standardizedFileURL
            let scope = AgentConfigScope.project(standardized)
            entries += jsonServers(
                at: standardized.appendingPathComponent(".mcp.json"),
                key: "mcpServers", client: .claudeCode, scope: scope, reader: &reader, settingsSecrets: &settingsSecrets,
                disabledNames: disabledEverywhere
                    .union(disabledProjectJSON[standardized.path] ?? [])
                    .union(disabledMcpJSONServers(
                        in: standardized.appendingPathComponent(".claude/settings.json"), reader: &reader
                    ))
                    .union(disabledMcpJSONServers(
                        in: standardized.appendingPathComponent(".claude/settings.local.json"), reader: &reader
                    ))
            )
            entries += jsonServers(
                at: standardized.appendingPathComponent(".cursor/mcp.json"),
                key: "mcpServers", client: .cursor, scope: scope, reader: &reader, settingsSecrets: &settingsSecrets
            )
            entries += jsonServers(
                at: standardized.appendingPathComponent(".vscode/mcp.json"),
                key: "servers", client: .vscode, scope: scope, reader: &reader, settingsSecrets: &settingsSecrets
            )
            // In the home folder this is the user file read above.
            if standardized != homeDirectory.standardizedFileURL {
                entries += jsonServers(
                    at: standardized.appendingPathComponent(".gemini/settings.json"),
                    key: "mcpServers", client: .gemini, scope: scope, reader: &reader, settingsSecrets: &settingsSecrets
                )
            }
            let codexURL = standardized.appendingPathComponent(".codex/config.toml")
            if standardized != homeDirectory.standardizedFileURL,
               let root = reader.readTOML(codexURL, maximumBytes: limits.maximumConfigBytes) {
                entries += codexServers((codexURL, root), scope: scope, settingsSecrets: &settingsSecrets)
            }
            for name in ["opencode.json", "opencode.jsonc"] {
                entries += jsonServers(
                    at: standardized.appendingPathComponent(name),
                    key: "mcp", client: .opencode, scope: scope, reader: &reader, settingsSecrets: &settingsSecrets
                )
            }
        }
        return entries
    }

    // MARK: - ~/.claude.json

    struct ClaudeStateProject {
        let path: String
        let servers: [String: Any]
        let disabledServers: Set<String>
        let disabledMcpJSONServers: Set<String>
    }

    /// Plucks only MCP-related keys. Everything else in the object (account,
    /// tokens, history, caches) is dropped when this returns.
    static func pluckClaudeState(_ object: [String: Any]) -> (userServers: [String: Any], projects: [ClaudeStateProject]) {
        let user = object["mcpServers"] as? [String: Any] ?? [:]
        var projects: [ClaudeStateProject] = []
        if let projectMap = object["projects"] as? [String: Any] {
            for (path, raw) in projectMap {
                guard path.hasPrefix("/"), let project = raw as? [String: Any] else { continue }
                let servers = project["mcpServers"] as? [String: Any] ?? [:]
                let disabled = Set(AgentConfigJSON.stringArray(project["disabledMcpServers"]))
                let disabledJSON = Set(AgentConfigJSON.stringArray(project["disabledMcpjsonServers"]))
                guard !servers.isEmpty || !disabledJSON.isEmpty || !disabled.isEmpty else { continue }
                projects.append(ClaudeStateProject(
                    path: path,
                    servers: servers,
                    disabledServers: disabled,
                    disabledMcpJSONServers: disabledJSON
                ))
            }
        }
        return (user, projects)
    }

    // MARK: - Generic parsing

    private func codexServers(
        _ config: (url: URL, root: [String: TOMLValue]),
        scope: AgentConfigScope,
        settingsSecrets: inout [SettingsSecret]
    ) -> [MCPServerEntry] {
        let object = Self.jsonObject(from: config.root)
        settingsSecrets += SettingsSecretFinder.find(in: object, file: config.url, skipping: ["mcp_servers"])
        return servers(
            from: object["mcp_servers"] as? [String: Any] ?? [:],
            client: .codex, scope: scope, file: config.url
        )
    }

    /// `disabledMcpjsonServers` from one Claude Code settings file. "A
    /// disabledMcpjsonServers entry in any settings file still rejects the
    /// server" (code.claude.com/docs/en/mcp, checked 2026-12-25).
    private func disabledMcpJSONServers(in url: URL, reader: inout AgentConfigFileReader) -> Set<String> {
        let object = reader.readJSONObject(url, maximumBytes: limits.maximumConfigBytes) ?? [:]
        return Set(AgentConfigJSON.stringArray(object["disabledMcpjsonServers"]))
    }

    private func jsonServers(
        at url: URL,
        key: String,
        client: AIClient,
        scope: AgentConfigScope,
        reader: inout AgentConfigFileReader,
        settingsSecrets: inout [SettingsSecret],
        disabledNames: Set<String> = []
    ) -> [MCPServerEntry] {
        guard let object = reader.readJSONObject(url, maximumBytes: limits.maximumConfigBytes) else { return [] }
        settingsSecrets += SettingsSecretFinder.find(in: object, file: url, skipping: [key])
        var servers = object[key] as? [String: Any] ?? [:]
        if client == .opencode {
            servers = Self.opencodeServers(in: servers)
        }
        return self.servers(from: servers, client: client, scope: scope, file: url, disabledNames: disabledNames)
    }

    /// opencode's config moved servers from directly under `mcp` to
    /// `mcp.servers` (opencode.ai/docs/mcp-servers, checked 2026-11-19).
    /// Reads the new layout when present, otherwise the old one, skipping
    /// `mcp`-level settings such as `timeout`.
    static func opencodeServers(in mcp: [String: Any]) -> [String: Any] {
        if let servers = mcp["servers"] as? [String: Any] {
            return servers
        }
        return mcp.filter { $0.key != "servers" && $0.value is [String: Any] }
    }

    func servers(
        from object: [String: Any],
        client: AIClient,
        scope: AgentConfigScope,
        file: URL,
        disabledNames: Set<String> = []
    ) -> [MCPServerEntry] {
        object.keys.sorted().prefix(limits.maximumServersPerFile).compactMap { name in
            guard let definition = object[name] as? [String: Any] else { return nil }
            return Self.entry(
                name: name,
                definition: definition,
                client: client,
                scope: scope,
                file: file,
                forcedDisabled: disabledNames.contains(name)
            )
        }
    }

    static func entry(
        name: String,
        definition: [String: Any],
        client: AIClient,
        scope: AgentConfigScope,
        file: URL,
        forcedDisabled: Bool = false
    ) -> MCPServerEntry {
        // command may be a string ("npx") or, for opencode, an array (["npx", "-y", "pkg"]).
        var command: String?
        var args: [String] = []
        if let commandArray = definition["command"] as? [Any] {
            let parts = commandArray.compactMap { AgentConfigJSON.string($0) }
            command = parts.first
            args = Array(parts.dropFirst())
        } else {
            command = AgentConfigJSON.string(definition["command"])
        }
        args += AgentConfigJSON.stringArray(definition["args"])
        if command?.isEmpty == true { command = nil }

        let urlString = AgentConfigJSON.string(definition["url"])
            ?? AgentConfigJSON.string(definition["serverUrl"])
            ?? AgentConfigJSON.string(definition["httpUrl"])
        let type = AgentConfigJSON.string(definition["type"])?.lowercased()
        let remoteTypes: Set<String> = ["sse", "http", "streamable-http", "streamablehttp", "remote", "ws", "websocket"]
        let transport: MCPTransport
        if let type, remoteTypes.contains(type) {
            transport = .remote
        } else if command == nil, urlString != nil {
            transport = .remote
        } else {
            transport = .stdio
        }

        let envSource = definition["env"] ?? definition["environment"]
        let maskedEnv = AgentConfigJSON.stringPairs(envSource).map {
            AgentConfigSecretMasker.maskedPair(key: $0.0, value: $0.1)
        }
        let headerSource = definition["headers"] ?? definition["http_headers"]
        let maskedHeaders = AgentConfigJSON.stringPairs(headerSource).map {
            AgentConfigSecretMasker.maskedPair(key: $0.0, value: $0.1)
        }
        // Sign-in settings such as `oauth.client_secret` can hold a key too.
        let otherSecrets = SettingsSecretFinder.find(in: definition, file: file, skipping: [
            "command", "args", "env", "environment", "url", "serverUrl", "httpUrl", "headers", "http_headers",
        ]).map(\.value)
        let maskedArgs = AgentConfigSecretMasker.maskArguments(args)

        var enabled = true
        if AgentConfigJSON.bool(definition["disabled"]) == true { enabled = false }
        if AgentConfigJSON.bool(definition["enabled"]) == false { enabled = false }
        if forcedDisabled { enabled = false }

        return MCPServerEntry(
            name: name,
            client: client,
            scope: scope,
            transport: transport,
            command: command.map { maskCommand($0) },
            args: maskedArgs.args,
            maskedEnv: maskedEnv,
            maskedHeaders: maskedHeaders + otherSecrets,
            urlHost: urlString.flatMap(AgentConfigSecretMasker.host(of:)),
            configFile: file,
            enabled: enabled,
            hasInlineSecret: maskedArgs.foundSecret
                || command.map(AgentConfigSecretMasker.commandContainsSecret) == true
                || urlString.map(AgentConfigSecretMasker.urlContainsSecret) == true,
            workingDirectory: AgentConfigJSON.string(definition["cwd"]),
            remoteAddress: transport == .remote ? urlString : nil
        )
    }

    /// A `command` string can occasionally hold a whole command line.
    private static func maskCommand(_ command: String) -> String {
        guard command.contains(" ") || AgentConfigSecretMasker.commandContainsSecret(command) else { return command }
        return AgentConfigSecretMasker.redactCommand(command, maximumLength: 512)
    }

    // MARK: - TOML bridging

    /// Converts TOML values to the Foundation shapes the JSON path understands.
    static func jsonObject(from table: [String: TOMLValue]) -> [String: Any] {
        table.mapValues(jsonValue(from:))
    }

    private static func jsonValue(from value: TOMLValue) -> Any {
        switch value {
        case .string(let text): text
        case .integer(let number): NSNumber(value: number)
        case .double(let number): NSNumber(value: number)
        case .bool(let flag): NSNumber(value: flag)
        case .array(let items): items.map(jsonValue(from:))
        case .table(let inner): jsonObject(from: inner)
        case .other(let raw): raw
        }
    }
}
