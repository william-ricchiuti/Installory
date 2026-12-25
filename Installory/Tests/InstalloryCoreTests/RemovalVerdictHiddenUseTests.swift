import Foundation
import Testing
@testable import InstalloryCore

/// Packages that look unused in the package lists but are used in ways those
/// lists never record.
@Suite("Verdicts: use that package lists don't record")
struct RemovalVerdictHiddenUseTests {
    @Test("version managers and runtimes are caution without any hosted packages", arguments: [
        "fnm", "nvm", "nodenv", "volta", "asdf", "mise", "pyenv", "rbenv", "uv", "pipx", "rustup",
        "ruby", "ruby@3.3", "rust", "go", "openjdk", "openjdk@21", "bun", "deno", "pnpm", "yarn", "coreutils",
        "gh", "git-lfs", "git-delta", "pinentry-mac", "docker", "colima",
        "postgresql@17", "mysql", "redis", "nginx", "starship", "zoxide", "fzf", "zsh-autosuggestions",
        "readline", "xz", "tcl-tk", "poetry", "cocoapods", "pre-commit",
    ])
    func plumbingIsCaution(name: String) {
        let package = testRow(.brew, name)
        expectNotSafe(package, in: [package])
    }

    @Test("the same tools installed another way are caution too", arguments: [
        (PackageManager.npm, "n"), (.cargo, "fnm"), (.cargo, "starship"), (.cargo, "sccache"), (.pip, "uv"),
        (.pipx, "pre_commit"), (.uv, "Poetry"), (.pip, "virtualenv"), (.gem, "cocoapods"), (.npm, "pm2"),
    ])
    func sameToolFromAnotherManager(manager: PackageManager, name: String) {
        let package = testRow(manager, name, manager == .pip ? "/opt/homebrew/bin/python3.12" : nil)
        expectNotSafe(package, in: [package])
    }

    @Test("shells and every OpenSSL are left alone", arguments: ["bash", "zsh", "fish", "nushell", "openssl@1.1", "openssl@4"])
    func shellsAreLeftAlone(name: String) {
        let package = testRow(.brew, name)
        expectNotSafe(package, in: [package], .leaveAlone)
    }

    @Test("ordinary tools stay safe", arguments: ["jq", "ripgrep", "cmake", "gopls", "bunyan", "nnn", "bash-completion"])
    func ordinaryToolsStaySafe(name: String) {
        let package = testRow(.brew, name)
        #expect(testVerdict(package, in: [package]).safety == .safe)
        #expect(offeredNames([package]) == [name])
    }

    @Test("a custom denylist brings its own caution list")
    func customCautionList() {
        let jq = testRow(.brew, "jq")
        let list = Denylist(entries: [], cautionEntries: [.init(manager: .brew, namePattern: "jq", reason: "Because")])
        #expect(list.cautionReason(for: jq) == "Because")
        #expect(!list.isDenylisted(jq))
        #expect(Denylist(entries: []).cautionReason(for: testRow(.brew, "uv")) == nil)
        #expect([jq].orphanedPackages(denylist: list).isEmpty)
    }

    @Test("caution packages can still be removed with a script")
    func cautionStillScriptable() {
        let script = ScriptGenerator().generate(packages: [testRow(.brew, "colima")])
        #expect(script.warnedDenylisted.isEmpty)
        #expect(script.scriptText.contains("brew uninstall"))
    }

    @Test("a project's own Python packages name the project", arguments: [".venv", "venv"])
    func projectEnvironment(folder: String) {
        let torch = testRow(.pip, "torch", "/Users/demo/myapp/\(folder)/bin/python3.12", size: 900_000_000)
        expectNotSafe(torch, in: [torch])
        #expect(testVerdict(torch, in: [torch]).reasons.first?.contains("myapp") == true)
    }

    @Test("a package in a pyenv Python is not taken for a project's")
    func pyenvIsNotAProject() {
        let black = testRow(.pip, "black", "/Users/demo/.pyenv/versions/3.12.1/bin/python")
        #expect(testVerdict(black, in: [black]).safety == .safe)
    }

    @Test("gems that come with Ruby are caution, and bundler is left alone")
    func gemsThatComeWithRuby() {
        let folder = "/Users/demo/.rbenv/versions/3.4.1/lib/ruby/gems/3.4.0/specifications"
        for name in ["rake", "rbs", "test-unit", "typeprof", "csv"] {
            let gem = testRow(.gem, name, folder)
            expectNotSafe(gem, in: [gem])
        }
        let bundler = testRow(.gem, "bundler", folder)
        expectNotSafe(bundler, in: [bundler], .leaveAlone)
        let rails = testRow(.gem, "rails", folder)
        #expect(testVerdict(rails, in: [rails]).safety == .safe)
    }

    @Test("apps are never called safe or offered, fonts still are")
    func casks() {
        let app = testRow(.brewCask, "firefox", artifacts: ["Firefox.app"], size: 900_000_000)
        let font = testRow(.brewCask, "font-hack")
        expectNotSafe(app, in: [app, font])
        #expect(offeredNames([app, font]) == ["font-hack"])
    }

    @Test("a safe reason says what Installory can't see")
    func safeReasonHasItsLimit() {
        let jq = testRow(.brew, "jq")
        let bat = testRow(.cargo, "bat")
        #expect(testVerdict(jq, in: [jq]).reasons.first?.contains("your own scripts or apps might") == true)
        #expect(testVerdict(bat, in: [bat]).safety == .safe)
        #expect(testVerdict(bat, in: [bat]).reasons.first?.contains("can\u{2019}t see") == true)
    }
}
