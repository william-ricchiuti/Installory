import Foundation

/// Reads permission-related settings for Claude Code and Codex.
struct PermissionProfileCollector {
    let homeDirectory: URL
    let projectRoots: [URL]
    let limits: AgentConfigAuditor.Limits

    func collect(
        reader: inout AgentConfigFileReader,
        codexConfig: (url: URL, root: [String: TOMLValue])?,
        settingsSecrets: inout [SettingsSecret]
    ) -> [PermissionProfile] {
        var profiles: [PermissionProfile] = []
        let userSettings = homeDirectory.appendingPathComponent(".claude/settings.json")
        if let profile = claudeProfile(at: userSettings, scope: .user, reader: &reader, settingsSecrets: &settingsSecrets) {
            profiles.append(profile)
        }
        for project in projectRoots {
            let root = project.standardizedFileURL
            let shared = root.appendingPathComponent(".claude/settings.json")
            if let profile = claudeProfile(at: shared, scope: .project(root), reader: &reader, settingsSecrets: &settingsSecrets) {
                profiles.append(profile)
            }
            let local = root.appendingPathComponent(".claude/settings.local.json")
            if let profile = claudeProfile(at: local, scope: .local(root), reader: &reader, settingsSecrets: &settingsSecrets) {
                profiles.append(profile)
            }
        }
        if let codexConfig {
            profiles.append(Self.codexProfile(url: codexConfig.url, root: codexConfig.root))
        }
        return profiles
    }

    private func claudeProfile(
        at url: URL,
        scope: AgentConfigScope,
        reader: inout AgentConfigFileReader,
        settingsSecrets: inout [SettingsSecret]
    ) -> PermissionProfile? {
        guard let object = reader.readJSONObject(url, maximumBytes: limits.maximumConfigBytes) else {
            return nil
        }
        let profile = Self.claudeProfile(from: object, url: url, scope: scope, limits: limits)
        settingsSecrets += Self.writtenSecrets(in: object, profile: profile, file: url, limits: limits)
        return profile
    }

    /// Keys written in the rules, the hooks or any other setting. `env` has
    /// its own finding. "Yes, and don't ask again" saves a whole command, with
    /// the key that was in it, so rules are a common place for one.
    private static func writtenSecrets(
        in object: [String: Any], profile: PermissionProfile, file: URL, limits: AgentConfigAuditor.Limits
    ) -> [SettingsSecret] {
        // These hold commands that fetch a key, not the key.
        var found = SettingsSecretFinder.find(in: object, file: file, skipping: [
            "env", "permissions", "awsAuthRefresh", "awsCredentialExport", "gcpAuthRefresh",
        ])
        func add(_ key: String, _ texts: [String]) {
            for text in texts where AgentConfigSecretMasker.commandContainsSecret(text) {
                let entry = SettingsSecret(file: file, value: MaskedValue(
                    key: key, maskedValue: AgentConfigSecretMasker.redactCommand(text, maximumLength: 256), isLiteralSecret: true
                ))
                if !found.contains(entry) { found.append(entry) }
            }
        }
        // The profile was masked already: look again only where something was
        // hidden or cut off, because checking thousands of rules takes a while.
        func mayHoldKey(_ shown: [String]) -> Bool {
            shown.contains { $0.contains(AgentConfigSecretMasker.shortMask) || $0.hasSuffix("…") }
        }
        let permissions = object["permissions"] as? [String: Any] ?? [:]
        for (list, shown) in [("allow", profile.allow), ("ask", profile.ask), ("deny", profile.deny)] where mayHoldKey(shown) {
            add("permissions." + list, Array(AgentConfigJSON.stringArray(permissions[list]).prefix(limits.maximumRulesPerList)))
        }
        guard mayHoldKey(profile.hooks.flatMap(\.commands)) else { return found }
        for (event, value) in (object["hooks"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            let groups = (value as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            let hooks = groups + groups.flatMap { ($0["hooks"] as? [Any] ?? []).compactMap { $0 as? [String: Any] } }
            add("hooks." + event, hooks.prefix(limits.maximumHooks).compactMap { AgentConfigJSON.string($0["command"]) })
        }
        return found
    }

    static func claudeProfile(
        from object: [String: Any],
        url: URL,
        scope: AgentConfigScope,
        limits: AgentConfigAuditor.Limits
    ) -> PermissionProfile {
        let permissions = object["permissions"] as? [String: Any] ?? [:]
        let cap = limits.maximumRulesPerList
        let skipPrompt = AgentConfigJSON.bool(object["skipDangerousModePermissionPrompt"])
            ?? AgentConfigJSON.bool(permissions["skipDangerousModePermissionPrompt"])
        return PermissionProfile(
            tool: .claudeCode,
            scope: scope,
            configFile: url,
            allow: rules(permissions["allow"], cap: cap),
            ask: rules(permissions["ask"], cap: cap),
            deny: rules(permissions["deny"], cap: cap),
            defaultMode: AgentConfigJSON.string(permissions["defaultMode"]),
            hooks: hooks(from: object["hooks"], limit: limits.maximumHooks),
            maskedEnv: AgentConfigJSON.stringPairs(object["env"]).map {
                AgentConfigSecretMasker.maskedPair(key: $0.0, value: $0.1)
            },
            enableAllProjectMcpServers: AgentConfigJSON.bool(object["enableAllProjectMcpServers"]),
            skipDangerousModePermissionPrompt: skipPrompt,
            disableAllHooks: AgentConfigJSON.bool(object["disableAllHooks"]) == true,
            bypassPermissionsDisabled: AgentConfigJSON.string(permissions["disableBypassPermissionsMode"]) == "disable"
        )
    }

    /// Capped, redacted, de-duplicated rules in file order. A rule listed twice
    /// (or two rules that redact to the same text) would otherwise give the
    /// UI's `ForEach(id: \.self)` and the `broadAllowRule:<file>:<rule>`
    /// finding ids duplicate identities.
    private static func rules(_ value: Any?, cap: Int) -> [String] {
        uniqued(Array(AgentConfigJSON.stringArray(value).prefix(cap)).map(redactRule))
    }

    /// Removes repeats, keeping the first occurrence of each string.
    static func uniqued(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    /// Permission rules are usually short patterns, but "don't ask again"
    /// approvals can capture full command lines that include tokens.
    private static func redactRule(_ rule: String) -> String {
        UntrustedText.singleLine(AgentConfigSecretMasker.redactCommand(rule, maximumLength: 512))
    }

    private static func hookCommand(_ command: String) -> String {
        UntrustedText.singleLine(AgentConfigSecretMasker.redactCommand(joiningLines(command)))
    }

    /// A script of several lines as one line, with `;` where a new command
    /// starts. With only a space there, every program after the first line
    /// would read as a word of the first command.
    static func joiningLines(_ script: String) -> String {
        guard script.contains(where: \.isNewline) else { return script }
        var result = ""
        var quote: Character?
        var isEscaped = false
        var isComment = false
        for character in script.trimmingCharacters(in: .whitespacesAndNewlines) {
            if character.isNewline {
                if isEscaped {
                    // A backslash at the end of a line carries the command on.
                    result.removeLast()
                    result.append(" ")
                } else if quote != nil {
                    result.append(" ")
                } else {
                    while result.last?.isWhitespace == true { result.removeLast() }
                    result += result.isEmpty || result.last.map(";&|({".contains) == true ? " " : "; "
                }
                isEscaped = false
                isComment = false
                continue
            }
            if isComment {
                // An apostrophe in a comment doesn't open a quote.
                result.append(character == "'" || character == "\"" ? "\u{2019}" : character)
                continue
            }
            if !isEscaped {
                if let open = quote {
                    if character == open { quote = nil }
                } else if character == "'" || character == "\"" {
                    quote = character
                } else if character == "#", result.last.map({ $0.isWhitespace || $0 == ";" }) ?? true {
                    isComment = true
                }
            }
            isEscaped = character == "\\" && !isEscaped && quote != "'"
            result.append(character)
        }
        return result
    }

    /// Parses `hooks: { Event: [ { matcher, hooks: [ { type, command } ] } ] }`.
    static func hooks(from value: Any?, limit: Int) -> [AgentHook] {
        guard let events = value as? [String: Any] else { return [] }
        var result: [AgentHook] = []
        for event in events.keys.sorted() {
            guard let groups = events[event] as? [Any] else { continue }
            for case let group as [String: Any] in groups {
                let matcher = AgentConfigJSON.string(group["matcher"]).flatMap { $0.isEmpty ? nil : $0 }
                var commands: [String] = []
                if let hooks = group["hooks"] as? [Any] {
                    for case let hook as [String: Any] in hooks {
                        if let command = AgentConfigJSON.string(hook["command"]) {
                            commands.append(hookCommand(command))
                        } else if let type = AgentConfigJSON.string(hook["type"]) {
                            commands.append("(\(type) hook)")
                        }
                    }
                } else if let command = AgentConfigJSON.string(group["command"]) {
                    commands.append(hookCommand(command))
                }
                guard !commands.isEmpty else { continue }
                result.append(AgentHook(event: event, matcher: matcher, commands: uniqued(commands)))
                if result.count >= limit { return result }
            }
        }
        return result
    }

    /// Codex reads either `sandbox_mode` or the newer `default_permissions`
    /// (learn.chatgpt.com config reference, checked 2026-12-25). The built-in
    /// profiles mean the same as the old modes, so they're stored as those.
    static func codexProfile(url: URL, root: [String: TOMLValue]) -> PermissionProfile {
        let defaultPermissions = root["default_permissions"]?.stringValue
        let sandboxFromPermissions: String? = switch defaultPermissions?.lowercased() {
        case ":danger-full-access"?: "danger-full-access"
        case ":workspace"?: "workspace-write"
        case ":read-only"?: "read-only"
        case let other?: "custom profile \(other)"
        case nil: nil
        }
        return PermissionProfile(
            tool: .codex,
            scope: .user,
            configFile: url,
            hooks: codexHooks(root: root),
            approvalPolicy: approvalPolicy(root["approval_policy"]),
            sandboxMode: root["sandbox_mode"]?.stringValue ?? sandboxFromPermissions,
            defaultPermissions: defaultPermissions
        )
    }

    /// `approval_policy = { granular = { … } }` switches each kind of question
    /// on or off; with all of them off Codex never asks.
    private static func approvalPolicy(_ value: TOMLValue?) -> String? {
        if let text = value?.stringValue { return text }
        guard let granular = value?.tableValue?["granular"]?.tableValue else { return nil }
        let answers = granular.values.compactMap(\.boolValue)
        return !answers.isEmpty && !answers.contains(true) ? "never" : "granular"
    }

    /// `notify = ["program", "arg"]`: a program Codex starts by itself.
    private static func codexHooks(root: [String: TOMLValue]) -> [AgentHook] {
        let words = (root["notify"]?.arrayValue ?? []).compactMap(\.stringValue)
        guard !words.isEmpty else { return [] }
        let command = AgentConfigSecretMasker.maskArguments(words).args.joined(separator: " ")
        return [AgentHook(
            event: "Notification", matcher: nil,
            commands: [AgentConfigSecretMasker.redactCommand(command)]
        )]
    }
}
