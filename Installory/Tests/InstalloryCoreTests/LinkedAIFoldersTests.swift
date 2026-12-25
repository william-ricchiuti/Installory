import Foundation
import Testing
@testable import InstalloryCore

/// Real folders on disk: AI tool folders and files that are links, into
/// personal folders and elsewhere.
@Suite("AI folders and settings kept behind links")
struct LinkedAIFoldersTests {
    private typealias TemporaryHome = ScannerRealFoldersTests.TemporaryHome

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
}
