import Foundation
import Testing
@testable import InstalloryCore

/// Pins safety behaviour that no other test noticed breaking (found by
/// mutation testing in December 2026).
private func pkg(
    _ manager: PackageManager, _ name: String, _ qualifier: String? = nil,
    path: String? = nil, version: String = "1.0.0", deps: [String] = [],
    explicit: Bool = true, broken: Bool = false
) -> Package {
    Package(
        id: "\(manager.rawValue):\(qualifier ?? ""):\(name):\(path ?? "")", manager: manager, qualifier: qualifier,
        name: name, version: version, installPath: path.map { URL(fileURLWithPath: $0) }, installedAt: nil,
        installedAtConfidence: .unknown, sizeBytes: 10, isExplicit: explicit, isReadOnly: false,
        dependencies: deps, lastSeen: Date(timeIntervalSince1970: 1_710_000_000)
    )
}

private func verdict(_ package: Package, in all: [Package]) -> RemovalSafetyVerdict {
    RemovalSafetyAnalysis.verdict(
        for: package, reverseDependencyIndex: ReverseDependencyIndex(packages: all),
        orphanedIDs: Set(all.orphanedPackages().map(\.id))
    )
}

@Suite("Mutation gaps: verdicts")
struct MutationGapVerdictTests {
    @Test("a row with no removal command is never safe, even when nothing depends on it")
    func noCommandIsNotSafe() {
        let rows = [
            pkg(.pip, "certifi", "/opt/homebrew/opt/python@3.14/bin/python3.14"),
            pkg(.uv, "ruff", "relative/tools/ruff"),
            pkg(.brew, "-rf"),
        ]
        for row in rows { #expect(verdict(row, in: rows).safety == .caution, "\(row.name)") }
    }

    @Test("an implicit dependency says so")
    func implicitReason() {
        let row = pkg(.brew, "libpng", explicit: false)
        #expect(verdict(row, in: [row]).reasons == ["Installed automatically as a dependency"])
    }

    static let hosts: [(String, Package)] = [
        ("ruby@3.3", pkg(.gem, "rails", "/opt/homebrew/Cellar/ruby@3.3/3.3.5/lib/ruby/gems/3.3.0/specifications")),
        ("ruby@3.3", pkg(.gem, "rails", "/opt/homebrew/opt/ruby@3.3/lib/ruby/gems/3.3.0/specifications")),
        ("rbenv", pkg(.gem, "rails", "/Users/x/.rbenv/versions/3.3.0/lib/ruby/gems/3.3.0/specifications")),
        ("pyenv", pkg(.pip, "rich", "/Users/x/.pyenv/versions/3.12.1/bin/python3.12")),
        ("nodenv", pkg(.npm, "tsx", "/Users/x/.nodenv/versions/22.1.0/lib/node_modules")),
        ("nvm", pkg(.npm, "tsx", "/Users/x/.nvm/versions/node/v22.1.0/lib/node_modules")),
        ("volta", pkg(.npm, "tsx", "/Users/x/.volta/tools/image/packages/tsx/lib/node_modules")),
        ("fnm", pkg(.npm, "tsx", "/Users/x/.local/share/fnm/node-versions/v22.1.0/installation/lib/node_modules")),
        ("asdf", pkg(.npm, "tsx", "/Users/x/.asdf/installs/nodejs/22.1.0/lib/node_modules")),
        ("mise", pkg(.npm, "tsx", "/Users/x/.local/share/mise/installs/node/22.1.0/lib/node_modules")),
    ]

    @Test("a runtime that hosts tools is not safe and not listed as possibly unused", arguments: Self.hosts)
    func hostIsNotSafe(name: String, hosted: Package) {
        let host = pkg(.brew, name, path: "/opt/homebrew/Cellar/\(name)/1.0")
        let all = [host, hosted]
        #expect(verdict(host, in: all).safety == .caution)
        #expect(!all.orphanedPackages().contains { $0.id == host.id })
    }

    @Test("every built-in denylist entry is leave-alone", arguments: [
        (PackageManager.brew, "git"), (.brew, "curl"), (.brew, "wget"), (.brew, "openssl"), (.brew, "openssl@3"),
        (.brew, "ca-certificates"), (.brew, "gnupg"), (.brew, "gpg"), (.brew, "python@3.14"), (.brew, "node"),
        (.brew, "node@22"), (.brew, "ffmpeg"), (.brew, "sqlite"), (.pip, "pip"), (.pip, "setuptools"),
        (.pip, "wheel"), (.npm, "npm"), (.npm, "corepack"),
    ])
    func denylist(manager: PackageManager, name: String) {
        let row = pkg(manager, name)
        #expect(verdict(row, in: [row]).safety == .leaveAlone)
        let script = ScriptGenerator().generate(packages: [row])
        #expect(script.warnedDenylisted == [row])
    }

    @Test("uv tool and gem names compare the way their managers compare them")
    func nameNormalisation() {
        #expect(PackageIdentity.normalizedName("Foo_.Bar", manager: .uv) == "foo-bar")
        #expect(PackageIdentity.normalizedName("Foo", manager: .brew) == "foo")
    }
}

#if os(macOS) || os(Linux)
/// Runs quoting helpers through a real shell. Only `printf` runs, never a manager.
@Suite("Mutation gaps: shell quoting", .serialized)
struct MutationGapShellTests {
    private func run(_ shell: String, _ script: String, _ env: [String: String] = [:]) throws -> (Int32, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("q-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appendingPathComponent("aXb"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", script]
        process.currentDirectoryURL = dir
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": "/HOME", "X": "EXPANDED"].merging(env) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static let hostile = [
        "plain", "", " ", "a b", "it's", "\"q\"", "$X", "$(echo HIT)", "`echo HIT`", "a\\b", "\\$X", "a;echo HIT",
        "=ls", "a|b&c", "<x>", "~", "~root", "#c", "!x", "*", "a?b", "a[X]b", "{a,b}", "a\necho HIT", "a\nid", "(x)", "\t", "é→",
    ]

    @Test("shellArgument passes each value through bash and zsh unchanged", arguments: hostile, ["/bin/bash", "/bin/zsh"])
    func argumentRoundTrip(value: String, shell: String) throws {
        guard FileManager.default.isExecutableFile(atPath: shell) else { return }
        let output = try run(shell, "printf '<%s>' \(shellArgument(value))").1
        #expect(output == "<\(value)>")
    }

    @Test("the echo preview prints the command and never expands or runs it", arguments: hostile, ["/bin/bash", "/bin/zsh"])
    func echoPreview(value: String, shell: String) throws {
        guard FileManager.default.isExecutableFile(atPath: shell), !value.contains("\\") else { return }
        let output = try run(shell, shellEchoLine(for: "rm \(shellArgument(value))")).1
        #expect(output == "→ \(shellCommentText("rm \(shellArgument(value))"))\n")
    }

    @Test("a backslash in a name can't end the preview string early")
    func echoBackslash() throws {
        #expect(shellEchoLine(for: #"a\"#) == #"echo "→ a\\""#)
        #expect(try run("/bin/bash", shellEchoLine(for: #"a\"#)).0 == 0)
    }

    @Test("a comment never spans lines", arguments: ["\n", "\r", "\r\n", "\u{85}", "\u{2028}", "\u{2029}", "\u{0B}", "\u{1B}[2J"])
    func comments(separator: String) {
        let text = shellCommentText("a\(separator)b")
        #expect(!text.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0) })
    }

    @Test("a failed step is named at the end and fails the script; the others still run")
    func failingStepIsReported() throws {
        let bin = FileManager.default.temporaryDirectory.appendingPathComponent("bin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bin) }
        for tool in ["brew", "cargo"] {
            let file = bin.appendingPathComponent(tool)
            try "#!/bin/bash\necho \"RAN \(tool) $*\"\ncase \" $* \" in *\" aaa \"*) exit 1;; esac\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let script = ScriptGenerator().generate(packages: [pkg(.brew, "aaa"), pkg(.brew, "bbb"), pkg(.cargo, "ccc")]).scriptText
        let (status, output) = try run("/bin/bash", script, ["PATH": bin.path + ":/usr/bin:/bin"])
        #expect(status == 1)
        #expect(output.contains("RAN brew uninstall --formula bbb"))
        #expect(output.contains("RAN cargo uninstall ccc"))
        #expect(output.contains("These steps failed:\n  Homebrew Formulae: aaa\n"))
        #expect(!output.contains("Done."))
    }
}
#endif

@Suite("Mutation gaps: scripts")
struct MutationGapScriptTests {
    private func script(_ packages: [Package], _ strategy: RemovalStrategy = .uninstall) -> [String] {
        ScriptGenerator().generate(packages: packages, strategy: strategy).scriptText.components(separatedBy: "\n")
    }

    @Test("pip on an Intel Homebrew Python is a comment too", arguments: [
        "/usr/local/opt/python@3.13/bin/python3.13", "/usr/local/Cellar/python@3.13/3.13.1/bin/python3.13",
        "/opt/homebrew/bin/python3",
    ])
    func protectedPython(interpreter: String) {
        let row = pkg(.pip, "rich", interpreter)
        #expect(!row.isRemovalScriptEligible)
        #expect(!script([row]).contains { !$0.hasPrefix("#") && $0.contains("pip uninstall") })
    }

    @Test("commands are exactly these, with no extra flags")
    func exactCommands() {
        let g = ScriptGenerator()
        #expect(g.removalCommand(for: pkg(.brew, "jq")) == "HOMEBREW_NO_AUTOREMOVE=1 brew uninstall --formula jq")
        #expect(g.removalCommand(for: pkg(.brewCask, "iina")) == "HOMEBREW_NO_AUTOREMOVE=1 brew uninstall --cask iina")
        #expect(g.removalCommand(for: pkg(.cargo, "bat")) == "cargo uninstall bat")
    }

    @Test("Trash names stay inside the Trash folder", arguments: ["..", ".", "", " ", "\n"])
    func trashName(raw: String) { #expect(TrashPlan.safeName(raw) == "item") }

    @Test("Trash names never hold a path separator")
    func trashNameSlash() { #expect(TrashPlan.safeName("../../x") == ".._.._x") }

    @Test("a Trash folder that can't be made is reported, and its name holds the time")
    func trashFolder() {
        let lines = script([pkg(.agentSkill, "s", "/Users/x/.claude/skills", path: "/Users/x/.claude/skills/s")], .trash)
        let make = lines.first { $0.hasPrefix("mkdir -p") } ?? ""
        #expect(make.hasSuffix("|| failed+=(\"Trash folder\")"))
        #expect(make.range(of: #"installory-[0-9]{10}""#, options: .regularExpression) != nil)
    }
}

@Suite("Mutation gaps: secrets and personal folders")
struct MutationGapSecretTests {
    @Test("each credential word marks a key name", arguments: [
        "KEY", "APIKEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "PASS", "PWD", "AUTH", "AUTHORIZATION",
        "CREDENTIAL", "CREDENTIALS", "COOKIE", "PRIVATE", "WEBHOOK", "DSN", "PAT", "BEARER", "PASSPHRASE",
        "ACCESSKEY", "ACCESSTOKEN", "CLIENTSECRET", "DBPASSWORD", "PGPASS", "OLDPWD",
    ])
    func keyNames(word: String) {
        #expect(SecretRedaction.isSecretKeyName("ACME_\(word)"))
        #expect(!SecretRedaction.redact("ACME_\(word)=hunter2x", replacement: "[REDACTED]").contains("hunter2x"))
    }

    private static let body = "Ab1" + String(repeating: "x9Zq", count: 9)
    static let tokens: [String] = [
        "sk-" + "ant-short_12", "sk-" + "proj-" + body, "sk" + "_live_" + body, "pk" + "_test_" + body,
        "gh" + "o_" + body, "github" + "_pat_" + body, "glpat" + "-" + body, "xox" + "b-1234567890-ab",
        "AK" + "IA" + "ABCDEFGHIJKLMNOP", "AI" + "za" + body, "npm" + "_" + body, "hf" + "_" + body,
        "pypi" + "-" + body, "eyJ" + "hbGciOiJI.eyJzdWIiOiIx.SflKxwRJSMeKKF2QT4",
    ]

    @Test("each token format is redacted with no key name beside it", arguments: Self.tokens)
    func tokenFormats(token: String) {
        #expect(!SecretRedaction.redact("echo \(token) done", replacement: "X").contains(token))
        #expect(SecretRedaction.looksLikeToken(token))
    }

    static let shapes: [(String, String)] = [
        ("-----BEGIN RSA PRIVATE KEY-----\nMIIhunter\n-----END RSA PRIVATE KEY-----", "MIIhunter"),
        ("open https://discord.com/api/webhooks/123/hunterhunter", "hunterhunter"),
        ("open https://acme.webhook.office.com/webhookb2/hunterhunter", "hunterhunter"),
        ("open https://hooks.slack.com/services/T0/B0/hunterhunter", "hunterhunter"),
        ("git clone https://user:hunter2x@host/r", "hunter2x"),
        ("say Bearer hunter2x", "hunter2x"),
        ("curl -u admin:hunter2x https://x", "hunter2x"),
        ("docker login -u me -p hunter2x reg", "hunter2x"),
        ("sshpass -p hunter2x ssh h", "hunter2x"),
        ("mysql -u root -phunter2x db", "hunter2x"),
        ("tool --password hunter2x go", "hunter2x"),
        ("tool --password=hunter2x go", "hunter2x"),
        ("DB_PASS=pa$$w0rd go", "w0rd"),
        ("DB_PASS=abc12 go", "abc12"),
    ]

    @Test("each command shape loses its secret", arguments: Self.shapes)
    func commandShapes(input: String, secret: String) {
        #expect(!SecretRedaction.redact(input, replacement: "X").contains(secret))
    }

    @Test("masks show 4 characters at most, and none of a short value")
    func mask() {
        #expect(AgentConfigSecretMasker.mask("abcdefgh") == "abcd…")
        #expect(AgentConfigSecretMasker.mask("abcdefg") == "••••")
        #expect(AgentConfigSecretMasker.urlContainsSecret("https://u:p@h/"))
    }

    @Test("every personal folder is skipped", arguments: [
        "Documents", "Desktop", "Downloads", "Pictures", "Movies", "Music", "Library", "Public", "Applications",
        ".Trash", "My Photos.photoslibrary", "Old.photolibrary", "M.musiclibrary", "T.tvlibrary",
    ])
    func personal(name: String) {
        let home = URL(fileURLWithPath: "/Users/x")
        #expect(PersonalFolders.isPersonal(home.appendingPathComponent(name), home: home))
        #expect(!PersonalFolders.isPersonal(home.appendingPathComponent("code/\(name)"), home: home))
    }

    @Test("Homebrew's folders are never projects", arguments: ["/opt/homebrew", "/usr/local", "/usr/local/Homebrew"])
    func toolPrefix(path: String) { #expect(PersonalFolders.isToolPrefix(URL(fileURLWithPath: path))) }

    @Test("a first user message is never kept, whichever agent it came from")
    func firstMessageDropped() {
        let redactor = ProvenanceRedactor(homeDirectory: URL(fileURLWithPath: "/Users/x"))
        let codex = ProvenanceEvidence.CodexContext(
            sessionId: "s", projectPath: "/p", sessionSummary: nil, firstUserMessage: "private words",
            bashInvocation: "brew install jq", timestamp: Date())
        let opencode = ProvenanceEvidence.OpenCodeContext(
            sessionId: "s", projectPath: "/p", sessionSummary: nil, firstUserMessage: "private words",
            bashInvocation: "brew install jq", timestamp: Date())
        #expect(redactor.redact(codex).firstUserMessage == nil)
        #expect(redactor.redact(opencode).firstUserMessage == nil)
    }

    @Test("a uv environment path with .. or . is never a target", arguments: [
        "/Users/x/uv/tools/../../ruff", "/Users/x/./uv/tools/ruff", "/ruff", "ruff",
    ])
    func uvTarget(path: String) { #expect(UvToolEnvironmentIdentity.target(from: path) == nil) }
}
