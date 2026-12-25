import Foundation
import Testing
@testable import InstalloryCore

/// Real folders on disk: AI tool folders and files that are links, into
/// personal folders and elsewhere.
@Suite("AI folders and settings kept behind links")
struct LinkedAIFoldersTests {
    private typealias TemporaryHome = ScannerRealFoldersTests.TemporaryHome

    private static let server = #"{"mcpServers":{"notes":{"command":"npx","args":["notes-mcp"]}}}"#

    /// Everything that was listed, opened or looked at inside `folder`.
    private func touched(_ folder: String, in home: TemporaryHome, _ trace: DirectoryAccessTrace) -> [String] {
        let system = SystemDirectoryAccessProvider()
        let inside = home.url.appendingPathComponent(folder).path
        return trace.entries
            .filter { [.contents, .data, .metadata].contains($0.operation) }
            // `metadata` doesn't follow a link at the end of the path.
            .map { entry in
                entry.operation == .metadata
                    ? system.resolvingSymlinks(at: entry.url.deletingLastPathComponent())
                        .appendingPathComponent(entry.url.lastPathComponent).path
                    : system.resolvingSymlinks(at: entry.url).path
            }
            .filter { $0 == inside || $0.hasPrefix(inside + "/") }
    }

    private func audit(
        _ home: TemporaryHome, projects: [String] = [], trace: DirectoryAccessTrace = DirectoryAccessTrace()
    ) -> AgentConfigAudit {
        AgentConfigAuditor(
            homeDirectory: home.url,
            projectRoots: projects.map { home.url.appendingPathComponent($0) },
            fileAccess: TracingDirectoryAccessProvider(base: SystemDirectoryAccessProvider(), trace: trace)
        ).audit()
    }

    private func scan(
        _ home: TemporaryHome, granting: [String] = [], trace: DirectoryAccessTrace = DirectoryAccessTrace()
    ) async throws -> [Package] {
        let access = TracingDirectoryAccessProvider(base: SystemDirectoryAccessProvider(), trace: trace)
        let grants = [home.url] + granting.map { home.url.appendingPathComponent($0) }
        let scanners: [any PackageScanner] = [
            AgentSkillScanner(homeDirectory: home.url, environment: .empty, grantedURLs: grants, directoryAccess: access),
            AgentCliScanner(homeDirectory: home.url, environment: .empty, grantedURLs: grants, directoryAccess: access),
            EditorExtensionScanner(homeDirectory: home.url, environment: .empty, grantedURLs: grants, directoryAccess: access),
        ]
        var found: [Package] = []
        for scanner in scanners where await scanner.isAvailable() { found += try await scanner.scan() }
        return found
    }

    // MARK: - Scanners

    static let roots = [
        ".agents/skills", ".claude/skills", ".codex/skills", ".cursor/skills", ".gemini/skills",
        ".config/opencode/skills", ".config/opencode/skill", ".opencode/skills",
        ".vscode/extensions", ".cursor/extensions",
        ".agents", ".claude", ".codex", ".cursor", ".gemini", ".vscode", ".config", ".config/opencode",
    ]

    @Test("no AI or editor folder is followed into Documents, and each is followed elsewhere", arguments: roots)
    func linkedRoots(root: String) async throws {
        for (place, isRead) in [("Documents/kept", false), ("dotfiles/kept", true)] {
            let home = try TemporaryHome()
            for inner in ["", "skills/", "opencode/skills/"] {
                try home.write("\(place)/\(inner)diary/SKILL.md", "---\nname: diary\n---")
            }
            for inner in ["", "extensions"] {
                try home.addExtension("\(place)/\(inner)", publisher: "a", name: "b", version: "1.0.0")
            }
            try home.link(root, to: place)
            let trace = DirectoryAccessTrace()
            // `~/.claude` itself is a row when only its skills are linked.
            let found = try await scan(home, trace: trace).filter { $0.manager != .agentCli }
            #expect(found.isEmpty != isRead, "\(place)")
            #expect(touched(place, in: home, trace).isEmpty != isRead, "\(place)")
        }
    }

    @Test("a single skill kept in Documents is named, and read only when Documents is allowed")
    func linkedSkill() async throws {
        let home = try TemporaryHome()
        try home.write("Documents/diary/SKILL.md", "---\nname: diary\ndescription: Private\n---")
        try home.link(".claude/skills/diary", to: "Documents/diary")
        try home.write(".claude/skills/file/notes.txt")
        try home.link(".claude/skills/file/SKILL.md", to: "Documents/diary/SKILL.md")
        try home.write("dotfiles/plan/SKILL.md", "---\nname: plan\ndescription: Plans\n---")
        try home.link(".claude/skills/plan", to: "dotfiles/plan")

        let trace = DirectoryAccessTrace()
        let skills = try await scan(home, trace: trace).filter { $0.manager == .agentSkill }
        #expect(skills.map(\.name) == ["diary", "file", "plan"])
        #expect(skills.map(\.summary) == [nil, nil, "Plans"])
        #expect(skills.allSatisfy { $0.installPath != nil })
        #expect(touched("Documents", in: home, trace) == [])

        let allowed = try await scan(home, granting: ["Documents"]).filter { $0.manager == .agentSkill }
        #expect(allowed.map(\.summary) == ["Private", "Private", "Plans"])
    }

    // MARK: - AI Setup

    @Test("settings behind a link into Documents are shown as not checked", arguments: [
        (".claude", "settings.json"), (".codex", "config.toml"), (".cursor", "mcp.json"), (".gemini", "settings.json"),
        (".config", "opencode/opencode.json"), (".codeium", "windsurf/mcp_config.json"),
        ("Library/Application Support/Claude", "claude_desktop_config.json"),
    ])
    func linkedSettingsFolder(folder: String, file: String) throws {
        let home = try TemporaryHome()
        try home.write("Documents/kept/\(file)", Self.server)
        for name in ["CLAUDE.md", "AGENTS.md", "GEMINI.md"] { try home.write("Documents/kept/\(name)", "Private") }
        try home.link(folder, to: "Documents/kept")
        let trace = DirectoryAccessTrace()
        let result = audit(home, trace: trace)
        #expect(touched("Documents", in: home, trace) == [])
        #expect(result.servers.isEmpty && result.instructionFiles.isEmpty && result.permissionProfiles.isEmpty)
        #expect(result.unreadableFiles.map(\.path.path) == [home.url.appendingPathComponent(folder).path])
        #expect(result.unreadableSettingsFileCount == 1)
        let findings = result.findings.filter { $0.kind == .configFileUnreadable }
        #expect(findings.map(\.title) == ["Didn't check ~/\(folder)"])
        #expect(findings.allSatisfy { $0.severity == .warning && $0.explanation.contains("personal folder") })
    }

    @Test("a single settings or instruction file kept in Documents isn't opened; one in dotfiles is")
    func linkedFiles() throws {
        for (place, isRead) in [("Documents/kept", false), ("dotfiles", true)] {
            let home = try TemporaryHome()
            try home.write("\(place)/claude.json", Self.server)
            try home.link(".claude.json", to: "\(place)/claude.json")
            try home.write("\(place)/settings.json", #"{"permissions":{"allow":["Bash(ls)"]}}"#)
            try home.link(".claude/settings.json", to: "\(place)/settings.json")
            try home.write("\(place)/CLAUDE.md", "Be kind")
            try home.link(".claude/CLAUDE.md", to: "\(place)/CLAUDE.md")
            try home.write("\(place)/rules/a.mdc", "Rule")
            try home.link("code/app/.cursor/rules", to: "\(place)/rules")
            let trace = DirectoryAccessTrace()
            let result = audit(home, projects: ["code/app"], trace: trace)
            #expect(touched(place, in: home, trace).isEmpty != isRead)
            #expect(result.servers.map(\.name) == (isRead ? ["notes"] : []))
            #expect(result.permissionProfiles.count == (isRead ? 1 : 0))
            #expect(result.unreadableFiles.count == (isRead ? 0 : 4))
            #expect(result.unreadableSettingsFileCount == (isRead ? 0 : 2))
            // The link itself is in an ordinary folder, so it's still listed.
            let claude = try #require(result.instructionFiles.first)
            #expect(claude.isSymlink && !claude.isBrokenSymlink)
            #expect(claude.lineCount == (isRead ? 1 : nil))
            #expect(result.instructionFiles.count == (isRead ? 2 : 1))
        }
    }

    @Test("allowing the folder itself makes the audit follow the link")
    func allowedFolder() throws {
        let home = try TemporaryHome()
        try home.write("Documents/kept/mcp.json", Self.server)
        try home.link(".cursor", to: "Documents/kept")
        let result = audit(home, projects: ["Documents/kept"])
        #expect(result.servers.map(\.name) == ["notes"])
        #expect(result.unreadableFiles.isEmpty)
    }

    @Test("Node versions kept in Documents aren't listed to look for a program")
    func linkedNodeVersions() throws {
        let home = try TemporaryHome()
        try home.write("Documents/nvm/versions/node/v22.0.0/bin/npx")
        try home.link(".nvm", to: "Documents/nvm")
        try home.write(".cursor/mcp.json", Self.server)
        let trace = DirectoryAccessTrace()
        #expect(audit(home, trace: trace).servers.count == 1)
        #expect(touched("Documents", in: home, trace) == [])
    }

    // MARK: - Hooks

    @Test("every program in a hook of several lines counts as used")
    func hookLines() throws {
        let script = """
        # Don't skip this
        FILE=$(jq -r .file)
        if [ -n "$FILE" ]; then
          shfmt -w \\
            "$FILE"
        fi
        gum style 'two
        lines' &&
          fd .\r\nterminal-notifier -message hi

        """
        #expect(PermissionProfileCollector.joiningLines("a \\\n  b\n\nc '1\n2' |\nd") == "a    b; c '1 2' | d")
        #expect(PermissionProfileCollector.joiningLines("jq .") == "jq .")

        let json = try JSONSerialization.data(withJSONObject: [
            "hooks": ["Stop": [["hooks": [["type": "command", "command": script]]]]],
        ])
        let home = try TemporaryHome()
        try home.write(".claude/settings.json", String(decoding: json, as: UTF8.self))
        let result = audit(home)
        let command = try #require(result.permissionProfiles.first?.hooks.first?.commands.first)
        #expect(command.split(whereSeparator: { $0.isNewline }).count == 1)
        let uses = ProgramsInUse(audit: result)
        for name in ["jq", "shfmt", "gum", "fd", "terminal-notifier"] {
            #expect(uses.reason(for: testRow(.brew, name)) == "A hook in Claude Code uses it", "\(name)")
        }
        #expect(uses.reason(for: testRow(.brew, "lines")) == nil)
    }
}
