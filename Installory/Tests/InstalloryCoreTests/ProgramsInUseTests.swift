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

    private static func uvTool(_ name: String) -> Package {
        testRow(.uv, name, "/Users/demo/.local/share/uv/tools/\(name)")
    }

    /// Commands as they are really written in settings files.
    static let odd: [(String, [String], Package)] = [
        ("/opt/homebrew/bin/npx", ["-y", "firecrawl-mcp"], testRow(.npm, "firecrawl-mcp", modules)),
        ("/opt/homebrew/bin/npx -y firecrawl-mcp", [], testRow(.npm, "firecrawl-mcp", modules)),
        ("npx", ["--registry", "https://r.example.com", "firecrawl-mcp"], testRow(.npm, "firecrawl-mcp", modules)),
        ("mcp-server-filesystem", ["/tmp"], testRow(.npm, "@modelcontextprotocol/server-filesystem", modules)),
        ("playwright-mcp", [], testRow(.npm, "@playwright/mcp", modules)),
        ("node", ["~/.nvm/versions/node/v22.1.0/lib/node_modules/@demo/server/index.js"], testRow(.npm, "@demo/server", modules)),
        ("env", ["-u", "NODE_OPTIONS", "FOO=1", "uvx", "mcp-server-git@latest"], uvTool("mcp-server-git")),
        ("/usr/bin/env", ["-S", "uvx mcp-server-git"], uvTool("mcp-server-git")),
        ("uvx", ["--index-url", "https://pypi.example.com/simple", "mcp-server-git"], uvTool("mcp-server-git")),
        ("uvx", ["-p", "3.12", "--from=mcp_server_git[all]>=1", "x"], uvTool("mcp-server-git")),
        ("uvx", ["--from", "git+https://git.example.com/me/mcp-server-git.git@main", "x"], uvTool("mcp-server-git")),
        ("uv", ["--quiet", "tool", "run", "mcp-server-git"], uvTool("mcp-server-git")),
        ("pipx", ["run", "--spec", "mcp-server-git==1", "x"], testRow(.pipx, "mcp-server-git")),
        ("op", ["run", "--env-file=.env", "--", "github-mcp-server", "stdio"], testRow(.brew, "github-mcp-server")),
        ("mcp-proxy", ["--port=8080", "uvx", "mcp-server-git"], uvTool("mcp-server-git")),
        ("npx", ["-y", "supergateway", "--stdio", "npx -y firecrawl-mcp"], testRow(.npm, "firecrawl-mcp", modules)),
        ("bundle", ["exec", "my-mcp"], testRow(.gem, "my-mcp")),
        ("mise", ["exec", "node@22", "--", "npx", "firecrawl-mcp"], testRow(.npm, "firecrawl-mcp", modules)),
        ("~/.pyenv/versions/3.12.1/bin/python", ["server.py"], testRow(.pip, "fastmcp", python)),
        ("$HOME/.pyenv/versions/3.12.1/bin/fastmcp-run", [], testRow(.pip, "fastmcp", python)),
        ("/opt/homebrew/bin/python3", ["server.py"], testRow(.pip, "fastmcp", "/opt/homebrew/bin/python3.12")),
        ("/usr/local/bin/docker", ["run", "-i", "--rm", "mcp/time"], testRow(.brew, "docker")),
    ]

    @Test("less usual ways to write a server command are understood", arguments: Self.odd)
    func oddServerCommands(command: String, args: [String], package: Package) {
        #expect(ProgramsInUse(servers: [server(command, args)]).reason(for: package) != nil)
        #expect(ProgramsInUse(servers: [server(command, args, enabled: false)]).reason(for: package) == nil)
    }

    @Test("a program in Homebrew's shared folder says nothing about the Python packages there")
    func sharedFolderIsNotAPython() {
        let numpy = testRow(.pip, "numpy", "/opt/homebrew/bin/python3.12")
        for command in ["/opt/homebrew/bin/npx", "/opt/homebrew/bin/uvx", "/opt/homebrew/bin/python3.13"] {
            #expect(ProgramsInUse(servers: [server(command, ["some-server"])]).reason(for: numpy) == nil, "\(command)")
        }
        #expect(ProgramsInUse(servers: [server("/opt/homebrew/bin/python3.12", ["x.py"])]).reason(for: numpy) != nil)
    }

    @Test("Docker's own arguments don't mark packages as used")
    func dockerArguments() {
        let uses = ProgramsInUse(servers: [server("docker", ["run", "--name", "jq", "-e", "KEY", "mcp/ripgrep", "--port", "1"])])
        #expect(uses.reason(for: testRow(.brew, "jq")) == nil)
        #expect(uses.reason(for: testRow(.brew, "ripgrep")) == nil)
    }

    @Test("a strange server name can't break up the sentence")
    func strangeServerName() {
        let entry = MCPServerEntry(
            name: "a\nb" + String(repeating: "x", count: 5_000), client: .cursor, scope: .user, transport: .stdio,
            command: "jq", args: [], maskedEnv: [], urlHost: nil, configFile: URL(fileURLWithPath: "/x"), enabled: true
        )
        let reason = ProgramsInUse(servers: [entry]).reason(for: testRow(.brew, "jq")) ?? ""
        #expect(reason.hasPrefix("Your MCP server \u{201C}a bx"))
        #expect(!reason.contains("\n") && reason.count < 120)
    }

    @Test("very long or deeply nested commands end quickly")
    func hostileCommands() {
        let nested = String(repeating: "bash -c \"npx -- ", count: 2_000)
        let wide = Array(repeating: "npx $(npx a b) -- uvx x", count: 2_000)
        let start = ContinuousClock.now
        _ = ProgramsInUse(servers: [server(nested, wide), server("npx", wide), server("bash", ["-c", nested])])
        #expect(ContinuousClock.now - start < .seconds(5))
    }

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
