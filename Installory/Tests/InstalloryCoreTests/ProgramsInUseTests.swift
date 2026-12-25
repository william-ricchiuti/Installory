import Foundation
import Testing
@testable import InstalloryCore

@Suite("Verdicts: programs the user's AI tools run")
struct ProgramsInUseTests {
    private func server(_ command: String, _ args: [String] = [], enabled: Bool = true) -> MCPServerEntry {
        MCPServerEntry(
            name: "demo", client: .cursor, scope: .user, transport: .stdio, command: command, args: args,
            maskedEnv: [], urlHost: nil, configFile: URL(fileURLWithPath: "/Users/demo/.cursor/mcp.json"), enabled: enabled
        )
    }

    private func hooks(_ commands: String..., scope: AgentConfigScope = .user) -> PermissionProfile {
        PermissionProfile(
            tool: .claudeCode, scope: scope, configFile: URL(fileURLWithPath: "/Users/demo/.claude/settings.json"),
            hooks: [AgentHook(event: "Stop", matcher: nil, commands: commands)]
        )
    }

    private static let python = "/Users/demo/.pyenv/versions/3.12.1/bin/python3.12"
    private static let modules = "/opt/homebrew/lib/node_modules"

    static let started: [(String, [String], Package)] = [
        ("uvx", ["mcp-server-git"], testRow(.brew, "uv")),
        ("uvx", ["--from", "Mcp_Server_Git==1.2", "run"],
         testRow(.uv, "mcp-server-git", "/Users/demo/.local/share/uv/tools/mcp-server-git")),
        ("github-mcp-server", ["stdio"], testRow(.brew, "github-mcp-server")),
        ("/opt/homebrew/bin/github-mcp-server", ["stdio"], testRow(.brew, "github-mcp-server")),
        ("/opt/homebrew/opt/my-tool/bin/serve", [], testRow(.brew, "my-tool")),
        ("docker", ["run", "-i"], testRow(.brew, "docker")),
        ("npx", ["-y", "@playwright/mcp@latest"], testRow(.npm, "@playwright/mcp", modules)),
        ("npx -y", ["firecrawl-mcp"], testRow(.npm, "firecrawl-mcp", modules)),
        ("node", ["\(modules)/@demo/server/dist/index.js"], testRow(.npm, "@demo/server", modules)),
        ("python3", ["-m", "mcp_server_time"], testRow(.pip, "mcp-server-time", python)),
        (python, ["server.py"], testRow(.pip, "fastmcp", python)),
        ("bash", ["-lc", "exec my-cargo-tool --stdio"], testRow(.cargo, "my-cargo-tool")),
        ("serve-bin", [], testRow(.cargo, "serve", artifacts: ["/Users/demo/.cargo/bin/serve-bin"])),
        ("java", ["-jar", "x.jar"], testRow(.brew, "openjdk@21")),
        ("/Applications/Helper.app/Contents/MacOS/mcp", [], testRow(.brewCask, "helper-app", artifacts: ["Helper.app"])),
    ]

    @Test("a program an MCP server starts is caution and names the server", arguments: Self.started)
    func serverPrograms(command: String, args: [String], package: Package) {
        let uses = ProgramsInUse(servers: [server(command, args)])
        expectNotSafe(package, in: [package], uses: uses)
        #expect(testVerdict(package, in: [package], uses: uses).reasons
            == ["Your MCP server \u{201C}demo\u{201D} in Cursor uses it"])
    }

    @Test("programs in hooks are found through pipes, quotes and wrappers")
    func hookPrograms() {
        let uses = ProgramsInUse(servers: [], permissionProfiles: [hooks(
            #"FILE="$(jq -r .file)" && if fd . ; then /usr/bin/env X=1 shfmt -w "$(gum choose)"; fi | xargs -0 rg foo"#,
            "npx prettier --write ."
        )])
        for name in ["jq", "fd", "shfmt", "gum", "ripgrep"] {
            #expect(uses.reason(for: testRow(.brew, name)) == "A hook in Claude Code uses it", "\(name)")
        }
        #expect(uses.reason(for: testRow(.npm, "prettier")) != nil)
        #expect(uses.reason(for: testRow(.brew, "choose")) == nil)
        #expect(uses.reason(for: testRow(.brew, "foo")) == nil)
    }

    @Test("an AI tool that is set up on this Mac is not safe")
    func toolItself() {
        let cli = testRow(.npm, "@anthropic-ai/claude-code", Self.modules)
        expectNotSafe(cli, in: [cli], uses: ProgramsInUse(servers: [], permissionProfiles: [hooks()]))
        // A shared project file doesn't show that this user runs the tool.
        let shared = hooks(scope: .project(URL(fileURLWithPath: "/Users/demo/app")))
        let uses = ProgramsInUse(servers: [], permissionProfiles: [shared])
        #expect(testVerdict(cli, in: [cli], uses: uses).safety == .safe)
    }

    @Test("a server that is switched off, or no audit, changes nothing")
    func nothingInUse() {
        let jq = testRow(.brew, "jq")
        #expect(ProgramsInUse(servers: [server("jq", enabled: false)]).reason(for: jq) == nil)
        #expect(ProgramsInUse(audit: nil) == .none)
        #expect(testVerdict(jq, in: [jq]).safety == .safe)
    }

    @Test("the audit initialiser reads servers and hooks, and a match never softens a verdict")
    func fromAudit() {
        let uses = ProgramsInUse(audit: AgentConfigAudit(
            servers: [server("ripgrep-mcp"), server("git")], instructionFiles: [],
            permissionProfiles: [hooks("terminal-notifier -message hi")], findings: [], unreadableFiles: []
        ))
        #expect(uses.reason(for: testRow(.brew, "terminal-notifier")) != nil)
        #expect(uses.reason(for: testRow(.cargo, "ripgrep-mcp")) != nil)
        let git = testRow(.brew, "git")
        #expect(testVerdict(git, in: [git], uses: uses).safety == .leaveAlone)
    }
}
