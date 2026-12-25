import Foundation
import Testing
@testable import InstalloryCore

/// One realistic developer's Mac, checked as a whole. Single-package tests can't
/// show that the verdicts are still useful together: too few safe packages and
/// nobody can clean up, too many and something needed is offered.
@Suite("Verdicts: a typical developer's Mac")
struct TypicalMacVerdictTests {
    private static let brewPython = "/opt/homebrew/bin/python3.13"
    private static let pyenv = "/Users/demo/.pyenv/versions/3.12.1/bin/python3.12"
    private static let venv = "/Users/demo/code/shop/.venv/bin/python3.12"
    private static let modules = "/opt/homebrew/lib/node_modules"
    private static let nvm = "/Users/demo/.nvm/versions/node/v22.1.0/lib/node_modules"
    private static let gems = "/Users/demo/.rbenv/versions/3.4.1/lib/ruby/gems/3.4.0/specifications"

    private static func automatic(_ package: Package) -> Package {
        Package(
            id: package.id, manager: package.manager, qualifier: package.qualifier, name: package.name,
            version: package.version, installPath: package.installPath, installedAt: package.installedAt,
            installedAtConfidence: .high, sizeBytes: package.sizeBytes, isExplicit: false, isReadOnly: false,
            dependencies: package.dependencies, lastSeen: package.lastSeen
        )
    }

    private static func rows(_ manager: PackageManager, _ names: String, _ qualifier: String? = nil) -> [Package] {
        names.split(separator: " ").map { testRow(manager, String($0), qualifier) }
    }

    private static func uvTool(_ name: String) -> Package {
        testRow(.uv, name, "/Users/demo/.local/share/uv/tools/\(name)")
    }

    /// Tools people try once and forget. These are what the app is for.
    static let removable: [Package] = {
        var all: [Package] = rows(.brew, """
            bat eza htop tree tldr hugo cmake ninja terraform kubernetes-cli helm awscli httpie wireshark neofetch \
            youtube-dl yt-dlp neovim graphviz watchman act
            """)
        all.append(testRow(.brew, "tmux", deps: ["libevent", "ncurses"]))
        all += rows(.npm, "typescript vercel netlify-cli nodemon serve", modules)
        all += rows(.npm, "http-server ts-node", nvm)
        all += rows(.pip, "jupyterlab black", pyenv)
        all.append(testRow(.pip, "matplotlib", pyenv, deps: ["numpy", "packaging"]))
        all += rows(.pipx, "black cookiecutter")
        all += ["ruff", "httpie"].map(uvTool)
        all += rows(.cargo, "ripgrep tokei cargo-edit")
        all.append(testRow(.gem, "rails", gems, deps: ["rake", "activesupport"]))
        all += rows(.brewCask, "font-fira-code")
        return all
    }()

    /// Losing any of these without a warning would break something.
    static let needed: [Package] = {
        var all: [Package] = rows(.brew, """
            git node python@3.13 ffmpeg openssl@3 fish gnupg pyenv nvm rbenv uv pipx go ruby openjdk@21 gh git-lfs \
            git-delta docker colima postgresql@17 redis nginx starship fzf zoxide direnv zsh-syntax-highlighting \
            readline xz pnpm yarn poetry pre-commit jq github-mcp-server terminal-notifier
            """)
        all += rows(.brew, "libevent ncurses gettext icu4c@77 libuv pcre2 zstd lz4").map(automatic)
        all += rows(.brewCask, "visual-studio-code docker-desktop firefox iterm2 rectangle")
        all += rows(.npm, "npm corepack pnpm firecrawl-mcp @anthropic-ai/claude-code", modules)
        all += rows(.pip, "pip setuptools wheel", brewPython)
        all += rows(.pip, "numpy packaging fastmcp", pyenv)
        all += rows(.pip, "django requests torch", venv)
        all += rows(.gem, "bundler rake activesupport csv debug", gems)
        all.append(uvTool("mcp-server-git"))
        all += rows(.editorExtension, "ms-python.python", "/Users/demo/.vscode/extensions")
        all += rows(.mas, "Xcode", "com.apple.dt.Xcode")
        all += rows(.agentCli, "claude-code", "/Users/demo/.claude")
        return all
    }()

    private static let uses = ProgramsInUse(
        servers: [
            ("npx", ["-y", "firecrawl-mcp"]), ("/opt/homebrew/bin/uvx", ["mcp-server-git"]),
            ("github-mcp-server", ["stdio"]), ("python3", ["-m", "fastmcp"]),
        ].map { command, args in
            MCPServerEntry(
                name: "demo", client: .claudeCode, scope: .user, transport: .stdio, command: command, args: args,
                maskedEnv: [], urlHost: nil, configFile: URL(fileURLWithPath: "/Users/demo/.claude.json"), enabled: true
            )
        },
        permissionProfiles: [PermissionProfile(
            tool: .claudeCode, scope: .user, configFile: URL(fileURLWithPath: "/Users/demo/.claude/settings.json"),
            hooks: [AgentHook(event: "Stop", matcher: nil, commands: ["jq -r .title | xargs terminal-notifier -message"])]
        )]
    )

    @Test("nothing needed is safe, and what people forgot about still is")
    func wholeMac() {
        let all = Self.removable + Self.needed
        #expect(all.count > 110)
        let index = ReverseDependencyIndex(packages: all)
        let orphans = Set(all.orphanedPackages(programsInUse: Self.uses).map(\.id))
        let safe = Set(all.filter {
            RemovalSafetyAnalysis.verdict(
                for: $0, reverseDependencyIndex: index, orphanedIDs: orphans, programsInUse: Self.uses
            ).safety == .safe
        }.map(\.id))
        #expect(Self.needed.filter { safe.contains($0.id) }.map(\.id) == [])
        #expect(Self.removable.filter { !safe.contains($0.id) }.map(\.id) == [])
        #expect(Set(offeredRows(all, uses: Self.uses, limit: 500).map(\.id)) == safe)
    }
}
