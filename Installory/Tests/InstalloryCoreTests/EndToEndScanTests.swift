import Foundation
import GRDB
import Testing
@testable import InstalloryCore

/// One Mac, from scan to script: real files under a temporary folder, read by
/// every scanner, stored in a real database and turned into everything a user
/// can copy or save. Everything on this Mac is made up, the sign-ins too.
@Suite("End to end")
struct EndToEndScanTests {
    // MARK: - The Mac

    /// Maps `/Users/will`, `/opt/homebrew` and the rest of the disk into a
    /// temporary folder, notes what is opened, and can refuse a folder the way
    /// the sandbox does.
    final class FakeMac: DirectoryAccessProvider, @unchecked Sendable {
        let root: URL
        private let system = SystemDirectoryAccessProvider()
        private let lock = NSLock()
        private var opened: Set<String> = []
        private var refused: [String] = []

        init() throws {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("installory-e2e-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            root = folder.resolvingSymlinksInPath()
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func real(_ path: String) -> URL { URL(fileURLWithPath: root.path + path) }
        func refuse(_ paths: [String]) { lock.withLock { refused = paths } }
        var openedPaths: Set<String> { lock.withLock { opened } }

        private func open(_ url: URL) throws -> URL {
            let path = resolvingSymlinks(at: url).path
            let isRefused = lock.withLock {
                opened.insert(path)
                return refused.contains { path == $0 || path.hasPrefix($0 + "/") }
            }
            if isRefused { throw CocoaError(.fileReadNoPermission) }
            return real(url.standardizedFileURL.path)
        }

        func contentsOfDirectory(at url: URL) throws -> [URL] {
            try system.contentsOfDirectory(at: open(url)).map { url.appendingPathComponent($0.lastPathComponent) }
        }
        func data(contentsOf url: URL) throws -> Data { try system.data(contentsOf: open(url)) }
        func data(contentsOf url: URL, maximumBytes: Int, from origin: BoundedReadOrigin) throws -> Data {
            try system.data(contentsOf: open(url), maximumBytes: maximumBytes, from: origin)
        }
        func fileExists(at url: URL) -> Bool { system.fileExists(at: real(url.path)) }
        func modificationDate(at url: URL) -> Date? { system.modificationDate(at: real(url.path)) }
        func metadata(at url: URL) throws -> FileSystemItemMetadata { try system.metadata(at: real(url.path)) }
        func resolvingSymlinks(at url: URL) -> URL {
            var path = real(url.standardizedFileURL.path).resolvingSymlinksInPath().path
            // macOS may leave "/private" in front of a path that doesn't exist.
            if path.hasPrefix("/private" + root.path) { path.removeFirst("/private".count) }
            guard path.hasPrefix(root.path) else { return URL(fileURLWithPath: path) }
            return URL(fileURLWithPath: "/" + path.dropFirst(root.path.count).drop { $0 == "/" })
        }

        // Building it

        func write(_ path: String, _ text: String = "x", at date: Date? = nil) throws {
            let file = real(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
            if let date { try age(path, date) }
        }
        func fill(_ path: String, bytes: Int) throws { try write(path, String(repeating: "x", count: bytes)) }
        func link(_ path: String, to target: String) throws {
            try FileManager.default.createDirectory(
                at: real(path).deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(at: real(path), withDestinationURL: real(target))
        }
        func age(_ path: String, _ date: Date) throws {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: real(path).path)
        }
        func remove(_ path: String) throws { try FileManager.default.removeItem(at: real(path)) }
    }

    static let home = URL(fileURLWithPath: "/Users/will")
    static let now = Date(timeIntervalSince1970: 1_795_000_000)
    static let installed = Date(timeIntervalSince1970: 1_780_000_000)

    /// Made-up sign-ins, one for each place a real one ends up.
    static let secrets = [
        "zshExport": "Zq8ExportValue41x", "curlHeader": "Zq8CurlHeader42x", "indexUser": "Zq8IndexPass43x",
        "mcpEnv": "Zq8McpEnvKey44xx", "mcpArg": "Zq8McpArgToken45x", "mcpUrl": "Zq8McpUrlToken46x",
        "cargoGit": "Zq8CargoGitTok47x", "claudeLog": "Zq8ClaudeLogPw48x", "codexLog": "Zq8CodexLogKey49x",
        "openCode": "Zq8OpenCodePw50x", "hook": "Zq8HookBearer51x", "allowRule": "Zq8AllowRule52xx",
        "privateNote": "Zq8PrivateNote53x", "npmGit": "Zq8NpmGitToken54x", "summary": "Zq8SessionTitle55",
    ]

    static func stamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date).replacingOccurrences(of: "Z", with: ".000Z")
    }

    static func build(_ mac: FakeMac) throws {
        let s = secrets
        let brew = "/opt/homebrew", home = home.path
        func formula(_ name: String, _ version: String, deps: [String] = [], explicit: Bool = true, bytes: Int = 40_000) throws {
            let keg = "\(brew)/Cellar/\(name)/\(version)"
            let needs = deps.map { #"{"full_name":"\#($0)","version":"1"}"# }.joined(separator: ",")
            try mac.write("\(keg)/INSTALL_RECEIPT.json", """
                {"installed_on_request":\(explicit),"installed_as_dependency":\(!explicit),
                 "time":\(Int(installed.timeIntervalSince1970)),"runtime_dependencies":[\(needs)]}
                """)
            try mac.fill("\(keg)/bin/\(name)", bytes: bytes)
            try mac.link("\(brew)/opt/\(name)", to: keg)
            try mac.link("\(brew)/bin/\(name)", to: "\(keg)/bin/\(name)")
        }
        try formula("git", "2.52.0", deps: ["pcre2"])
        try formula("pcre2", "10.47", explicit: false)
        try formula("node", "25.2.1", deps: ["openssl@3"])
        try formula("openssl@3", "3.6.0", explicit: false)
        try formula("python@3.13", "3.13.11", deps: ["openssl@3"], explicit: false)
        try formula("uv", "0.9.18", bytes: 90_000)
        try formula("jq", "1.8.1", deps: ["oniguruma"])
        try formula("oniguruma", "6.9.10", explicit: false)
        try formula("cowsay", "3.8.4", bytes: 200_000)
        try formula("wget", "1.25.0", deps: ["openssl@3"], bytes: 60_000)
        try formula("pipx", "1.8.0", deps: ["python@3.13"])
        try mac.link("\(brew)/Cellar/python@3.13/3.13.11/bin/python3.13", to: "\(brew)/Cellar/python@3.13/3.13.11/bin/python@3.13")
        try mac.link("\(brew)/bin/uvx", to: "\(brew)/Cellar/uv/0.9.18/bin/uv")
        for (cask, app) in [("iterm2", "iTerm"), ("font-fira-code", "FiraCode")] {
            try mac.write("\(brew)/Caskroom/\(cask)/.metadata/INSTALL_RECEIPT.json", """
                {"installed_on_request":true,"time":\(Int(installed.timeIntervalSince1970)),"runtime_dependencies":{},
                 "uninstall_artifacts":[{"app":["\(app).app"]}]}
                """)
            try mac.fill("\(brew)/Caskroom/\(cask)/3.6/\(app).app/x", bytes: 20_000)
        }

        func dist(_ site: String, _ name: String, _ version: String, _ more: String = "") throws {
            let info = "\(site)/\(name)-\(version).dist-info"
            try mac.write("\(info)/METADATA", "Metadata-Version: 2.1\nName: \(name)\nVersion: \(version)\n\(more)\n")
            try mac.write("\(info)/INSTALLER", "pip\n")
            try mac.write("\(info)/REQUESTED", "")
            try mac.write("\(info)/RECORD", "\(name)/__init__.py,,30000\n")
            try mac.fill("\(site)/\(name)/__init__.py", bytes: 30_000)
        }
        let site = "\(brew)/lib/python3.13/site-packages"
        try dist(site, "requests", "2.32.5", "Requires-Dist: urllib3<3,>=1.21.1")
        try dist(site, "urllib3", "2.6.2")
        let pyenv = "\(home)/.pyenv/versions/3.12.9"
        try mac.write("\(pyenv)/bin/python")
        try mac.write("\(pyenv)/bin/python3.12")
        try dist("\(pyenv)/lib/python3.12/site-packages", "httpie", "3.2.4", "Requires-Dist: requests[socks]>=2.22")

        func module(_ root: String, _ name: String, _ version: String, _ more: String = "") throws {
            try mac.write("\(root)/\(name)/package.json", #"{"name":"\#(name)","version":"\#(version)"\#(more)}"#)
            try mac.fill("\(root)/\(name)/index.js", bytes: 30_000)
        }
        try module("\(brew)/lib/node_modules", "npm", "11.6.4")
        try module("\(brew)/lib/node_modules", "typescript", "5.9.3")
        try module("\(brew)/lib/node_modules", "@anthropic-ai/claude-code", "2.1.0")
        try module("\(home)/.nvm/versions/node/v22.21.0/lib/node_modules", "typescript", "5.8.0")
        try module(
            "\(home)/.nvm/versions/node/v22.21.0/lib/node_modules", "inhouse", "1.0.0",
            #","_resolved":"git+https://will:\#(s["npmGit"]!)@git.example.com/inhouse.git""#
        )

        let pipx = "\(home)/.local/pipx/venvs/black"
        try mac.write("\(pipx)/pipx_metadata.json", #"{"main_package":{"package":"black","package_version":"25.12.0"}}"#)
        try dist("\(pipx)/lib/python3.13/site-packages", "black", "25.12.0")
        let ruff = "\(home)/.local/share/uv/tools/ruff"
        try mac.write("\(ruff)/uv-receipt.toml", "[tool]\nrequirements = [{ name = \"ruff\" }]\nentrypoints = []\n")
        try dist("\(ruff)/lib/python3.13/site-packages", "ruff", "0.14.10")

        try mac.write("\(home)/.cargo/.crates2.json", """
            {"installs":{"ripgrep 15.1.0 (registry+https://github.com/rust-lang/crates.io-index)":{"bins":["rg"]},
             "inhouse-cli 0.2.0 (git+https://will:\(s["cargoGit"]!)@git.example.com/cli.git#0123456789abcdef)":{"bins":["inhouse-cli"]}}}
            """)
        try mac.fill("\(home)/.cargo/bin/rg", bytes: 50_000)
        try mac.fill("\(home)/.cargo/bin/inhouse-cli", bytes: 50_000)

        let gems = "\(home)/.rbenv/versions/3.3.0/lib/ruby/gems/3.3.0"
        try mac.write("\(home)/.rbenv/versions/3.3.0/bin/ruby")
        try mac.write("\(gems)/specifications/cocoapods-1.16.2.gemspec", """
            Gem::Specification.new do |s|
              s.name = "cocoapods"
              s.version = "1.16.2"
            end
            """)
        try mac.fill("\(gems)/gems/cocoapods-1.16.2/lib/x.rb", bytes: 30_000)

        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleName": "Xcode", "CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": "26.2",
        ], format: .xml, options: 0)
        try mac.write("/Applications/Xcode.app/Contents/_MASReceipt/receipt")
        try mac.write("/Applications/Xcode.app/Contents/Info.plist", String(decoding: info, as: UTF8.self))

        func skill(_ path: String, _ name: String) throws {
            try mac.write("\(path)/SKILL.md", "---\nname: \(name)\ndescription: Helps with \(name)\n---\nBody\n")
        }
        try skill("\(home)/.claude/skills/pdf-tools", "pdf-tools")
        try skill("\(home)/.claude/skills/release-notes", "release-notes")
        try mac.link("\(home)/.codex", to: "\(home)/dotfiles/codex")
        try skill("\(home)/dotfiles/codex/skills/review", "review")
        for (folder, name, publisher, version) in [
            ("ms-python.python-2026.2.0-darwin-arm64", "python", "ms-python", "2026.2.0"),
            ("golang.go-0.50.0", "go", "golang", "0.50.0"),
            ("esbenp.prettier-vscode-12.0.0", "prettier-vscode", "esbenp", "12.0.0"),
        ] {
            try mac.write(
                "\(home)/.vscode/extensions/\(folder)/package.json",
                #"{"name":"\#(name)","publisher":"\#(publisher)","version":"\#(version)"}"#
            )
        }

        // AI setup, with sign-ins where people really put them.
        try mac.write("\(home)/.claude.json", """
            {"mcpServers":{
              "docs":{"command":"uvx","args":["docs-server","--token","\(s["mcpArg"]!)"],"env":{"DOCS_API_KEY":"\(s["mcpEnv"]!)"}},
              "remote":{"type":"http","url":"https://mcp.example.com/sse?api_key=\(s["mcpUrl"]!)"}},
             "projects":{"\(home)/code/api":{}}}
            """)
        try mac.write("\(home)/.claude/settings.json", """
            {"permissions":{"allow":["Bash(curl -H 'Authorization: Bearer \(s["allowRule"]!)' https://api.example.com)","Bash(jq:*)"],
              "defaultMode":"bypassPermissions"},
             "hooks":{"Stop":[{"hooks":[{"type":"command","command":"curl -H 'Authorization: Bearer \(s["hook"]!)' https://hooks.example.com"}]}]}}
            """)
        try mac.write("\(home)/.claude/CLAUDE.md", "Use plain words.\n")
        try mac.write("\(home)/dotfiles/codex/config.toml", "approval_policy = \"never\"\nsandbox_mode = \"danger-full-access\"\n")

        // Projects, and links that lead into personal folders.
        try mac.write("\(home)/code/api/package.json", #"{"name":"api"}"#)
        try mac.fill("\(home)/code/api/node_modules/express/index.js", bytes: 30_000)
        try mac.write("\(home)/code/api/.venv/pyvenv.cfg", "home = \(brew)/opt/python@3.13/bin\nversion = 3.13.11\n")
        try mac.link("\(home)/code/api/.venv/bin/python", to: "\(brew)/opt/python@3.13/bin/python3.13")
        try dist("\(home)/code/api/.venv/lib/python3.13/site-packages", "flask", "3.1.2")
        for folder in ["Documents", "Desktop", "Downloads", "Pictures", "Library/Mail", ".ssh", ".aws"] {
            try mac.write("\(home)/\(folder)/private.txt", s["privateNote"]!)
        }
        try mac.write("\(home)/Documents/work/package.json", #"{"name":"\#(s["privateNote"]!)"}"#)
        try skill("\(home)/Documents/skills/diary", s["privateNote"]!)
        try mac.link("\(home)/work", to: "\(home)/Documents/work")
        try mac.link("\(home)/code/taxes", to: "\(home)/Documents/work")

        // History
        let t = Int(installed.timeIntervalSince1970) - 30
        try mac.write("\(home)/.zsh_history", """
            : \(t - 500):0;export HOMEBREW_GITHUB_API_TOKEN=\(s["zshExport"]!) && brew install wget
            : \(t):0;curl -H 'X-Api-Key: \(s["curlHeader"]!)' https://x.example.com; brew install cowsay
            : \(t):0;pip install --index-url https://will:\(s["indexUser"]!)@pypi.example.com/simple requests
            : \(t):0;npm install -g typescript

            """)
        let when = stamp(installed.addingTimeInterval(-20))
        try mac.write("\(home)/.claude/projects/-Users-will-code-api/11111111-1111-4111-8111-111111111111.jsonl", """
            {"type":"user","sessionId":"11111111-1111-4111-8111-111111111111","timestamp":"\(when)","cwd":"\(home)/code/api","message":{"role":"user","content":"my password is \(s["claudeLog"]!)"}}
            {"type":"assistant","sessionId":"11111111-1111-4111-8111-111111111111","timestamp":"\(when)","cwd":"\(home)/code/api","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"mysql -p\(s["claudeLog"]!) -e 'select 1' && brew install jq"}}]}}

            """)
        try mac.write("\(home)/dotfiles/codex/sessions/2026/05/28/rollout-2026-05-28T10-00-00-22222222-2222-4222-8222-222222222222.jsonl", """
            {"timestamp":"\(when)","type":"session_meta","payload":{"id":"22222222-2222-4222-8222-222222222222","cwd":"\(home)/code/api"}}
            {"timestamp":"\(when)","type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\\"cmd\\":\\"OPENAI_API_KEY=\(s["codexLog"]!) ./run; brew install uv\\"}"}}

            """)
        try FileManager.default.createDirectory(
            at: mac.real("\(home)/.local/share/opencode"), withIntermediateDirectories: true
        )
        let queue = try DatabaseQueue(path: mac.real("\(home)/.local/share/opencode/opencode.db").path)
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT NOT NULL, title TEXT NOT NULL)")
            try db.execute(sql: "CREATE TABLE part (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)")
            try db.execute(
                sql: "INSERT INTO session VALUES ('ses_1', ?, ?)",
                arguments: ["\(home)/code/api", "Log in with password=\(s["summary"]!)"]
            )
            let ms = Int((installed.timeIntervalSince1970 - 10) * 1_000)
            try db.execute(sql: "INSERT INTO part VALUES ('p1', 'ses_1', \(ms), \(ms), ?)", arguments: [
                #"{"type":"tool","tool":"bash","state":{"input":{"command":"sshpass -p \#(s["openCode"]!) ssh box; brew install node"}}}"#,
            ])
        }
        try queue.close()
        // Same dates for everything, or "installed this week" would vary.
        let all = FileManager.default.enumerator(at: mac.root, includingPropertiesForKeys: [.isSymbolicLinkKey])
        while let url = all?.nextObject() as? URL {
            guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
            try FileManager.default.setAttributes([.modificationDate: installed], ofItemAtPath: url.path)
        }
    }

    // MARK: - What the app does

    static let granted = ["/Users/will", "/Users/will/code", "/opt/homebrew", "/Applications"].map { URL(fileURLWithPath: $0) }

    static func scanners(_ mac: FakeMac) -> [any PackageScanner] {
        let granted = granted
        return [
            BrewScanner(
                pathDiscovery: PathDiscovery(environment: .empty, homeDirectory: home) {
                    mac.fileExists(at: URL(fileURLWithPath: $0))
                },
                directoryAccess: mac,
                applicationDirectories: [URL(fileURLWithPath: "/Applications")]
            ),
            PipScanner(
                discovery: PythonInterpreterDiscovery(
                    directoryAccess: mac, homeDirectory: home, environment: .empty, projectVenvRoots: granted
                ),
                parser: DistInfoParser(directoryAccess: mac),
                directoryAccess: mac
            ),
            PipxScanner(directoryAccess: mac, homeDirectory: home, environment: .empty),
            UvToolScanner(homeDirectory: home, environment: .empty, directoryAccess: mac),
            NpmScanner(directoryAccess: mac, homeDirectory: home, environment: .empty),
            CargoScanner(directoryAccess: mac, homeDirectory: home, environment: .empty),
            GemScanner(directoryAccess: mac, homeDirectory: home, environment: .empty),
            MasScanner(directoryAccess: mac, homeDirectory: home),
            AgentSkillScanner(homeDirectory: home, environment: .empty, grantedURLs: granted, directoryAccess: mac),
            AgentCliScanner(homeDirectory: home, environment: .empty, grantedURLs: granted, directoryAccess: mac),
            EditorExtensionScanner(homeDirectory: home, environment: .empty, grantedURLs: granted, directoryAccess: mac),
        ]
    }

    static func scan(_ mac: FakeMac, lastKnown: [Package]) async -> (packages: [Package], statuses: [PackageManager: ScannerStatus]) {
        let scanners = scanners(mac)
        let managed = Dictionary(uniqueKeysWithValues: scanners.map { ($0.manager, $0.managedPackageManagers) })
        var packages = lastKnown
        var statuses: [PackageManager: ScannerStatus] = [:]
        for await event in await ScanCoordinator(
            scanners: scanners, lastKnown: lastKnown, directoryAccess: mac
        ).scan() {
            guard case let .scannerFinished(manager, status, found) = event else { continue }
            statuses[manager] = status
            packages = ScanInventoryReconciler.reconcile(
                existing: packages, scanned: found, managedManagers: managed[manager]!, status: status
            )
        }
        return (packages.sorted { $0.id < $1.id }, statuses)
    }

    static func history(_ mac: FakeMac, _ packages: [Package], _ database: InstalloryCore.Database) -> ProvenanceCollectionOutcome {
        let cache = ProvenanceFileCacheDAO(database: database)
        return ProvenanceCollector(
            shellCollector: ShellHistoryCollector(directoryAccess: mac, homeDirectory: home),
            claudeCodeCollector: ClaudeCodeLogCollector(directoryAccess: mac, homeDirectory: home, cache: cache),
            codexCollector: CodexLogCollector(directoryAccess: mac, homeDirectory: home, cache: cache),
            opencodeCollector: OpenCodeLogCollector(
                databasePath: mac.real("\(home.path)/.local/share/opencode/opencode.db")
            )
        ).collectWithOutcome(packages: packages)
    }

    static func databaseText(in folder: URL) throws -> String {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) }
            .joined()
    }

    // MARK: - Tests

    @Test("a whole Mac: every tool is found, nothing private is opened, no sign-in is kept or shown")
    func wholeMac() async throws {
        let mac = try FakeMac()
        try Self.build(mac)
        let folder = mac.root.appendingPathComponent("app-data")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = try InstalloryCore.Database(directory: folder)

        // Scan and save. The ids are written out because notes, pins and
        // history are stored under them: a changed id loses them on update.
        let (scanned, statuses) = await Self.scan(mac, lastKnown: [])
        for (manager, status) in statuses {
            guard case .succeeded = status else {
                Issue.record("\(manager.rawValue): \(status)")
                continue
            }
        }
        #expect(scanned.map(\.id).sorted() == Self.expectedIDs.sorted())
        try PackageDAO(database: database).replaceAll(with: scanned)
        let packages = try PackageDAO(database: database).loadAll()
        #expect(packages.map(\.id).sorted() == scanned.map(\.id))
        #expect(packages.first { $0.id.hasSuffix(":python") }?.name == "ms-python.python")

        // Install history
        let history = Self.history(mac, packages, database).merged(with: [:])
        let store = ProvenanceDAO(database: database)
        try await store.upsertAll(history)
        let saved = Dictionary(uniqueKeysWithValues: try await store.fetchAll().map { ($0.packageId, $0) })
        #expect(saved["brew::jq"]?.claudeCodeContext?.bashInvocation == "brew install jq")
        #expect(saved["brew::uv"]?.codexContext?.bashInvocation == "brew install uv")
        #expect(saved["brew::node"]?.opencodeContext?.bashInvocation == "brew install node")
        #expect(saved["brew::cowsay"]?.installCommand?.command == "brew install cowsay")
        #expect(saved["brew::git"]?.installCommand == nil)

        // Projects and AI setup
        let projects = try await ProjectWorkspaceScanner(
            grantedURLs: Self.granted, directoryAccess: mac, homeDirectory: Self.home
        ).scan()
        #expect(projects.map(\.path.path) == ["/Users/will/code/api"])
        let audit = AgentConfigAuditor(
            homeDirectory: Self.home, projectRoots: projects.map(\.path), fileAccess: mac
        ).audit()
        #expect(audit.servers.map(\.name).sorted() == ["docs", "remote"])
        #expect(audit.findings.filter { $0.severity == .critical }.count >= 3)

        // Verdicts
        let uses = ProgramsInUse(audit: audit)
        let index = ReverseDependencyIndex(packages: packages)
        let orphans = packages.orphanedPackages(programsInUse: uses)
        let verdicts = Dictionary(uniqueKeysWithValues: packages.map {
            ($0.id, RemovalSafetyAnalysis.verdict(
                for: $0, reverseDependencyIndex: index,
                orphanedIDs: Set(orphans.map(\.id)), programsInUse: uses
            ))
        })
        for id in ["brew::cowsay", "brew::jq", "cargo::ripgrep", "pipx:/Users/will/.local/pipx/venvs/black:black"] {
            #expect(verdicts[id]?.safety == .safe, "\(id)")
        }
        for id in [
            "brew::uv", "brew::pipx", "brew::pcre2", "brewCask::iterm2",
            "npm:/opt/homebrew/lib/node_modules:@anthropic-ai/claude-code",
            "pip:/Users/will/code/api/.venv/bin/python:flask",
        ] {
            #expect(verdicts[id]?.safety == .caution, "\(id)")
        }
        for id in ["brew::git", "brew::node", "brew::openssl@3", "mas::com.apple.dt.Xcode"] {
            #expect(verdicts[id]?.safety == .leaveAlone, "\(id)")
        }
        let space = FreeUpSpace.bundle(
            packages: packages, now: Self.now, reverseDependencyIndex: index, programsInUse: uses
        )
        #expect(space.candidates.first?.package.name == "cowsay")
        #expect(space.candidates.allSatisfy { verdicts[$0.package.id]?.safety == .safe })

        // Snapshot and saved setup, compared with the same Mac: no change.
        let snapshot = try await SnapshotManager(database: database).capture(
            packages: packages, reason: .manual, note: nil
        )
        let setup = try Baseline.fileContents(for: packages, homeDirectory: Self.home)
        let reread = try Baseline.decode(setup, homeDirectory: Self.home)
        for changes in [snapshotChanges(from: snapshot, to: packages), Baseline.changes(from: reread, to: packages)] {
            #expect(changes.added.isEmpty && changes.removed.isEmpty && changes.versionChanged.isEmpty)
        }

        // Everything a user can read, copy or save
        let prompts = AgentPromptBuilder(agent: .claudeCode, homeDirectory: Self.home)
        let cleanup = ScriptGenerator().generate(packages: packages)
        let exporter = InventoryExporter()
        var texts = [
            String(decoding: setup, as: UTF8.self),
            exporter.export(packages, format: .csv),
            exporter.export(packages, format: .json),
            exporter.export(packages, format: .markdown),
            EnvironmentReportRenderer().render(
                packages: packages, duplicateGroups: packages.crossManagerDuplicates(),
                orphans: orphans, now: Self.now, homeDirectory: Self.home
            ),
            prompts.cleanupPrompt(for: packages, verdicts: verdicts, maxListed: 100).body,
            cleanup.scriptText,
            ReinstallScriptGenerator().generate(removing: packages, cleanup: cleanup).scriptText,
            String(describing: audit),
            String(describing: saved),
            String(describing: packages),
        ]
        texts += packages.map {
            prompts.removalPrompt(for: $0, dependentsCount: 0, verdict: verdicts[$0.id]).body
        }
        #expect(texts.allSatisfy { !$0.isEmpty })
        let stored = try Self.databaseText(in: folder)
        #expect(stored.contains("brew::cowsay"))
        for (place, secret) in Self.secrets {
            #expect(!texts.contains { $0.contains(secret) }, "shown: \(place)")
            #expect(!stored.contains(secret), "stored: \(place)")
        }

        // Personal folders and key folders stay closed, also behind links.
        // Three package tools keep their files inside Library.
        let personal = ["Documents", "Desktop", "Downloads", "Pictures", "Library", ".ssh", ".aws"].map { "/Users/will/\($0)" }
        let toolFolders = ["Application Support/fnm", "Application Support/pipx", "pnpm"].map { "/Users/will/Library/\($0)/" }
        let wronglyOpened = mac.openedPaths.filter { path in
            personal.contains { path == $0 || path.hasPrefix($0 + "/") } && !toolFolders.contains { path.hasPrefix($0) }
        }
        #expect(wronglyOpened.isEmpty, "\(wronglyOpened.sorted())")
    }

    @Test("a later scan drops what was removed and keeps what it may no longer read")
    func laterScan() async throws {
        let mac = try FakeMac()
        try Self.build(mac)
        let before = await Self.scan(mac, lastKnown: []).packages

        try mac.remove("/opt/homebrew/Cellar/wget")
        try mac.remove("/Users/will/.local/share/uv")
        try mac.remove("/Users/will/.rbenv")
        mac.refuse(["/Users/will/.cargo", "/Users/will/.vscode", "/Users/will/.nvm"])
        let after = await Self.scan(mac, lastKnown: before).packages

        let gone = Set(before.map(\.id)).subtracting(after.map(\.id))
        #expect(gone.sorted() == [
            "brew::wget",
            "gem:/Users/will/.rbenv/versions/3.3.0/lib/ruby/gems/3.3.0/specifications:cocoapods:1.16.2",
            "uv:/Users/will/.local/share/uv/tools/ruff:ruff",
        ])
        #expect(Set(after.map(\.id)).isSubset(of: before.map(\.id)))
    }

    static let expectedIDs = [
        "agentCli:/Users/will/.claude:claude",
        "agentCli:/Users/will/.codex:codex",
        "agentSkill:/Users/will/.claude/skills:pdf-tools",
        "agentSkill:/Users/will/.claude/skills:release-notes",
        "agentSkill:/Users/will/.codex/skills:review",
        "brew::cowsay",
        "brew::git",
        "brew::jq",
        "brew::node",
        "brew::oniguruma",
        "brew::openssl@3",
        "brew::pcre2",
        "brew::pipx",
        "brew::python@3.13",
        "brew::uv",
        "brew::wget",
        "brewCask::font-fira-code",
        "brewCask::iterm2",
        "cargo::inhouse-cli",
        "cargo::ripgrep",
        "editorExtension:/Users/will/.vscode/extensions:go",
        "editorExtension:/Users/will/.vscode/extensions:prettier-vscode",
        "editorExtension:/Users/will/.vscode/extensions:python",
        "gem:/Users/will/.rbenv/versions/3.3.0/lib/ruby/gems/3.3.0/specifications:cocoapods:1.16.2",
        "mas::com.apple.dt.Xcode",
        "npm:/Users/will/.nvm/versions/node/v22.21.0/lib/node_modules:inhouse",
        "npm:/Users/will/.nvm/versions/node/v22.21.0/lib/node_modules:typescript",
        "npm:/opt/homebrew/lib/node_modules:@anthropic-ai/claude-code",
        "npm:/opt/homebrew/lib/node_modules:npm",
        "npm:/opt/homebrew/lib/node_modules:typescript",
        "pip:/Users/will/.pyenv/versions/3.12.9/bin/python:httpie",
        "pip:/Users/will/code/api/.venv/bin/python:flask",
        "pip:/opt/homebrew/opt/python@3.13/bin/python3.13:requests",
        "pip:/opt/homebrew/opt/python@3.13/bin/python3.13:urllib3",
        "pipx:/Users/will/.local/pipx/venvs/black:black",
        "uv:/Users/will/.local/share/uv/tools/ruff:ruff",
    ]
}
