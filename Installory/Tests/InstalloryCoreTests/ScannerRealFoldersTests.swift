import Foundation
import Testing
@testable import InstalloryCore

/// Folder layouts that real tools leave behind, written to a temporary folder
/// and read back through the provider the app uses.
@Suite("Scanners on real folder layouts")
struct ScannerRealFoldersTests {
    /// A temporary home folder, removed when the value goes away.
    final class TemporaryHome {
        let base: URL
        let url: URL

        init() throws {
            // Not the temporary folder: on a Mac that is /var/folders, a link to
            // /private/var, and the same file then has two spellings.
            base = try FileManager.default
                .url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .resolvingSymlinksInPath()
                .appendingPathComponent("installory-tests-\(UUID().uuidString)")
            url = base.appendingPathComponent("home")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        func write(_ path: String, _ text: String = "x", daysAgo: Double? = nil) throws {
            let file = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: file)
            if let daysAgo { try setAge(path, daysAgo: daysAgo) }
        }

        func setAge(_ path: String, daysAgo: Double) throws {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)],
                ofItemAtPath: url.appendingPathComponent(path).path
            )
        }

        func link(_ path: String, to target: String) throws {
            let link = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: link.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(
                at: link, withDestinationURL: url.appendingPathComponent(target)
            )
        }

        func remove(_ path: String) throws {
            try FileManager.default.removeItem(at: url.appendingPathComponent(path))
        }

        func addExtension(_ root: String, publisher: String, name: String, version: String, suffix: String = "") throws {
            try write(
                "\(root)/\(publisher).\(name)-\(version)\(suffix)/package.json",
                #"{"name":"\#(name)","publisher":"\#(publisher)","version":"\#(version)"}"#
            )
        }

        func addSkill(_ path: String, description: String = "Does a thing") throws {
            try write("\(path)/SKILL.md", "---\nname: x\ndescription: \(description)\n---\n")
        }
    }

    /// Refuses everything under some folders, the way the sandbox does for a
    /// folder that isn't granted.
    struct RefusingProvider: DirectoryAccessProvider {
        let base = SystemDirectoryAccessProvider()
        let refused: [URL]

        private func check(_ url: URL) throws {
            let path = url.standardizedFileURL.path
            if refused.contains(where: { path == $0.path || path.hasPrefix($0.path + "/") }) {
                throw CocoaError(.fileReadNoPermission)
            }
        }

        func contentsOfDirectory(at url: URL) throws -> [URL] {
            try check(url)
            return try base.contentsOfDirectory(at: url)
        }
        func data(contentsOf url: URL) throws -> Data {
            try check(url)
            return try base.data(contentsOf: url)
        }
        func fileExists(at url: URL) -> Bool { base.fileExists(at: url) }
        func modificationDate(at url: URL) -> Date? { base.modificationDate(at: url) }
        func metadata(at url: URL) throws -> FileSystemItemMetadata { try base.metadata(at: url) }
    }

    /// Scans, then merges the result the way the app does.
    private func rescan(
        _ scanner: any PackageScanner,
        lastKnown: [Package],
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider()
    ) async -> (status: ScannerStatus?, packages: [Package]) {
        let coordinator = ScanCoordinator(
            scanners: [scanner], lastKnown: lastKnown, directoryAccess: directoryAccess
        )
        var result: (ScannerStatus?, [Package]) = (nil, lastKnown)
        for await event in await coordinator.scan() {
            if case let .scannerFinished(_, status, packages) = event {
                result = (status, ScanInventoryReconciler.reconcile(
                    existing: lastKnown,
                    scanned: packages,
                    managedManagers: scanner.managedPackageManagers,
                    status: status
                ))
            }
        }
        return result
    }

    // MARK: - Editor extensions

    @Test("extensions of two publishers with the same name stay apart")
    func extensionPublishers() async throws {
        let home = try TemporaryHome()
        let root = ".vscode/extensions"
        try home.addExtension(root, publisher: "acme", name: "python", version: "1.0.0")
        try home.addExtension(root, publisher: "ms-python", name: "python", version: "2026.2.0", suffix: "-darwin-arm64")
        try home.addExtension(root, publisher: "golang", name: "go", version: "0.50.0")
        let packages = try await EditorExtensionScanner(homeDirectory: home.url).scan()

        #expect(Set(packages.map(\.name)) == ["acme.python", "ms-python.python", "golang.go"])
        #expect(Set(packages.map(\.id)).count == 3)
        // The id of an extension with an unshared name hasn't changed, so notes survive.
        let go = try #require(packages.first { $0.name == "golang.go" })
        #expect(go.id == "editorExtension:\(home.url.appendingPathComponent(root).path):go")

        let script = ScriptGenerator().generate(packages: [go])
        #expect(String(describing: script).contains("golang.go"))
    }

    @Test("an extension folder the editor has replaced is not listed")
    func obsoleteExtensions() async throws {
        let home = try TemporaryHome()
        let root = ".vscode/extensions"
        try home.addExtension(root, publisher: "ms-python", name: "python", version: "2026.2.0")
        try home.addExtension(root, publisher: "ms-python", name: "python", version: "2026.10.0")
        try home.addExtension(root, publisher: "old", name: "gone", version: "1.0.0")
        try home.write("\(root)/.obsolete", #"{"old.gone-1.0.0":true,"ms-python.python-2026.10.0":false}"#)
        let packages = try await EditorExtensionScanner(homeDirectory: home.url).scan()
        #expect(packages.map(\.name) == ["ms-python.python"])
        #expect(packages.map(\.version) == ["2026.10.0"])
    }

    @Test("a large extension manifest is still read, and folder names give a version")
    func extensionVersions() async throws {
        let home = try TemporaryHome()
        let filler = String(repeating: "a", count: 1_200_000)
        try home.write(
            ".vscode/extensions/eamodio.gitlens-17.0.0/package.json",
            #"{"name":"gitlens","publisher":"eamodio","version":"17.0.0","filler":"\#(filler)"}"#
        )
        #expect(try await EditorExtensionScanner(homeDirectory: home.url).scan().first?.version == "17.0.0")
        #expect(ExtensionIdentity.fromDirectoryName("ms-python.python-2026.2.0-darwin-arm64")
            == ExtensionIdentity(name: "ms-python.python", version: "2026.2.0"))
        #expect(ExtensionIdentity.fromDirectoryName("a.base16-tools-1.0.0-beta.1")
            == ExtensionIdentity(name: "a.base16-tools", version: "1.0.0"))
    }

    // MARK: - Linked and refused folders

    @Test("a linked .claude or .vscode folder is scanned and hides nothing else")
    func linkedFolders() async throws {
        let home = try TemporaryHome()
        try home.addSkill("dotfiles/claude/skills/foo")
        try home.link(".claude", to: "dotfiles/claude")
        try home.addSkill(".agents/skills/bar")
        try home.addExtension("disk/vscode/extensions", publisher: "golang", name: "go", version: "0.50.0")
        try home.link(".vscode", to: "disk/vscode")
        try home.addExtension(".cursor/extensions", publisher: "a", name: "b", version: "1.0.0")

        let skills = try await AgentSkillScanner(homeDirectory: home.url).scan()
        #expect(Set(skills.map(\.name)) == ["foo", "bar"])
        #expect(skills.allSatisfy { $0.summary == "Does a thing" && $0.installPath != nil })
        #expect(skills.first { $0.name == "foo" }?.installPath?.path
            == home.url.appendingPathComponent(".claude/skills/foo").path)
        let extensions = try await EditorExtensionScanner(homeDirectory: home.url).scan()
        #expect(Set(extensions.map(\.name)) == ["golang.go", "a.b"])
        let agents = try await AgentCliScanner(homeDirectory: home.url).scan()
        #expect(Set(agents.map(\.name)) == ["claude", "cursor"])
        #expect(agents.allSatisfy { $0.sizeBytes != nil })
    }

    @Test("a linked skills folder is scanned once, under its real path")
    func linkedSkillsFolder() async throws {
        let home = try TemporaryHome()
        try home.addSkill(".agents/skills/bar")
        try home.link(".claude/skills", to: ".agents/skills")
        try home.addSkill("dotfiles/codex/skills/baz")
        try home.link(".codex/skills", to: "dotfiles/codex/skills")
        let skills = try await AgentSkillScanner(homeDirectory: home.url).scan()
        #expect(Set(skills.compactMap(\.qualifier)) == [
            home.url.appendingPathComponent(".agents/skills").path,
            home.url.appendingPathComponent(".codex/skills").path,
        ])
        #expect(skills.count == 2)
    }

    @Test("one refused folder doesn't hide the others")
    func partlyRefused() async throws {
        let home = try TemporaryHome()
        try home.addExtension(".vscode/extensions", publisher: "golang", name: "go", version: "0.50.0")
        try home.addExtension(".cursor/extensions", publisher: "a", name: "b", version: "1.0.0")
        let access = RefusingProvider(refused: [home.url.appendingPathComponent(".cursor/extensions")])
        let scanner = EditorExtensionScanner(homeDirectory: home.url, directoryAccess: access)
        #expect(try await scanner.scan().map(\.name) == ["golang.go"])

        let all = RefusingProvider(refused: [home.url])
        await #expect(throws: (any Error).self) {
            try await EditorExtensionScanner(homeDirectory: home.url, directoryAccess: all).scan()
        }
    }

    @Test("packages in a folder that stopped being readable are kept, others update")
    func refusedFolderKeepsItsPackages() async throws {
        let home = try TemporaryHome()
        try home.addExtension(".vscode/extensions", publisher: "golang", name: "go", version: "0.50.0")
        try home.addExtension(".vscode/extensions", publisher: "x", name: "removed", version: "1.0.0")
        try home.addExtension(".cursor/extensions", publisher: "a", name: "b", version: "1.0.0")
        let before = try await EditorExtensionScanner(homeDirectory: home.url).scan()
        #expect(before.count == 3)

        try home.remove(".vscode/extensions/x.removed-1.0.0")
        let access = RefusingProvider(refused: [home.url.appendingPathComponent(".cursor/extensions")])
        let after = await rescan(
            EditorExtensionScanner(homeDirectory: home.url, directoryAccess: access),
            lastKnown: before,
            directoryAccess: access
        )
        #expect(Set(after.packages.map(\.name)) == ["golang.go", "a.b"])
    }

    @Test("a removed tool loses its packages, but only when its place can be read")
    func removedTool() async throws {
        let home = try TemporaryHome()
        try home.addSkill(".agents/skills/bar")
        try home.addExtension(".vscode/extensions", publisher: "golang", name: "go", version: "0.50.0")
        try home.write(".cargo/bin/rg")
        try home.write(".cargo/.crates2.json", #"{"installs":{"ripgrep 14.1.0 (registry+x)":{"bins":["rg"]}}}"#)
        try home.write(".gem/ruby/3.4.0/specifications/jekyll-4.3.0.gemspec")

        let makers: [@Sendable (any DirectoryAccessProvider) -> any PackageScanner] = [
            { [url = home.url] in AgentSkillScanner(homeDirectory: url, directoryAccess: $0) },
            { [url = home.url] in AgentCliScanner(homeDirectory: url, directoryAccess: $0) },
            { [url = home.url] in EditorExtensionScanner(homeDirectory: url, directoryAccess: $0) },
            { [url = home.url] in CargoScanner(directoryAccess: $0, homeDirectory: url, environment: .empty) },
            { [url = home.url] in GemScanner(directoryAccess: $0, homeDirectory: url, environment: .empty) },
        ]
        try home.write(".claude/settings.json")
        // The Mac that runs the test has gems of its own outside this home.
        func inHome(_ packages: [Package]) -> [Package] {
            packages.filter { package in
                let place = package.qualifier ?? ""
                return !["/opt/homebrew/", "/usr/local/", "/Library/", "/System/"].contains { place.hasPrefix($0) }
            }
        }
        var before: [[Package]] = []
        for make in makers { before.append(inHome(try await make(SystemDirectoryAccessProvider()).scan())) }
        #expect(before.allSatisfy { !$0.isEmpty })

        for folder in [".agents", ".vscode", ".cargo", ".gem", ".claude"] { try home.remove(folder) }
        let refused = RefusingProvider(refused: [home.url])
        for (make, packages) in zip(makers, before) {
            let unknown = await rescan(make(refused), lastKnown: packages, directoryAccess: refused)
            #expect(inHome(unknown.packages) == packages, "kept while home can't be read")
            let gone = await rescan(make(SystemDirectoryAccessProvider()), lastKnown: packages)
            #expect(inHome(gone.packages).isEmpty, "\(packages.map(\.id)) status \(String(describing: gone.status))")
        }
    }

    // MARK: - Agent tools

    @Test("an agent's size leaves out skills and extensions, and Claude Code shows its version")
    func agentSizeAndVersion() async throws {
        let home = try TemporaryHome()
        try home.write(".cursor/settings.json", "12345")
        try home.write(".cursor/extensions/a.b-1.0.0/main.js", String(repeating: "x", count: 1_000))
        try home.write(".claude/settings.json", "123")
        try home.write(".local/share/claude/versions/2.1.50")
        try home.link(".local/bin/claude", to: ".local/share/claude/versions/2.1.50")
        let agents = try await AgentCliScanner(homeDirectory: home.url).scan()
        #expect(agents.first { $0.name == "cursor" }?.sizeBytes == 5)
        #expect(agents.first { $0.name == "claude" }?.version == "2.1.50")
        #expect(agents.first { $0.name == "cursor" }?.version == "")
    }

    @Test("a linked SKILL.md is read, and a linked skill shows its description")
    func linkedSkills() async throws {
        let home = try TemporaryHome()
        try home.addSkill("store/one", description: "\"Fix issue #12 and #13\"")
        try FileManager.default.createDirectory(
            at: home.url.appendingPathComponent(".claude/skills/one"), withIntermediateDirectories: true
        )
        try home.link(".claude/skills/one/SKILL.md", to: "store/one/SKILL.md")
        try home.link(".claude/skills/two", to: "store/one")
        let skills = try await AgentSkillScanner(homeDirectory: home.url).scan()
        #expect(skills.map(\.name).sorted() == ["one", "two"])
        #expect(skills.allSatisfy { $0.installPath != nil && $0.summary == "Fix issue #12 and #13" })
    }

    @Test("skill descriptions keep wrapped lines and quoted hashes")
    func skillDescriptions() {
        let parse = { (text: String) in SkillManifestParser.parse(text).summary }
        #expect(parse("---\ndescription: 'Say \"it''s #1\"' # note\n---") == "Say \"it's #1\"")
        #expect(parse("---\ndescription: First line\n  second line\nversion: 1\n---") == "First line second line")
        #expect(parse("\u{FEFF}---\r\ndescription: Windows # note\r\n---\r\n") == "Windows")
        #expect(parse("---\ndescription: \"a \\\"b\\\" c\"\n---") == "a \"b\" c")
    }

    // MARK: - Projects

    private func projects(_ home: TemporaryHome, granting root: URL? = nil) async throws -> [ProjectWorkspace] {
        try await ProjectWorkspaceScanner(grantedURLs: [root ?? home.url], homeDirectory: home.url).scan()
    }

    @Test("a project committed or edited today isn't shown as old")
    func projectDates() async throws {
        let home = try TemporaryHome()
        for project in ["committed", "edited"] {
            try home.write("\(project)/package.json", "{}", daysAgo: 200)
            try home.write("\(project)/src/index.ts", daysAgo: project == "edited" ? 0 : 200)
            try home.setAge("\(project)/src", daysAgo: 200)
        }
        try home.write("committed/.git/logs/HEAD")
        try home.write("old/package.json", "{}", daysAgo: 200)
        let found = try await projects(home)
        #expect(found.filter { ProjectWorkspaceAnalysis.isStale($0, now: Date(), threshold: 90 * 86_400) }.map(\.name) == ["old"])
        #expect(found.count == 3)
    }

    @Test("tool folders and hidden folders in home are not projects")
    func toolFolders() async throws {
        let home = try TemporaryHome()
        try home.write(".nvm/package.json", "{}")
        try home.write(".oh-my-zsh/.git/HEAD")
        try home.write("work/package.json", "{}")
        #expect(try await projects(home).map(\.name) == ["work"])
        #expect(try await projects(home, granting: home.url.appendingPathComponent(".nvm")).isEmpty)
    }

    @Test("folders holding keys and passwords are never opened, whatever was granted")
    func secretFolders() async throws {
        let home = try TemporaryHome()
        let secret = [".ssh", ".gnupg", ".password-store", ".aws", ".kube", ".docker"]
        for name in secret {
            try home.write("\(name)/.git/HEAD")
            try home.write("work/\(name)/package.json", "{}")
        }
        try home.write("work/package.json", "{}")
        let grants = [home.url, home.base, home.url.appendingPathComponent("work")]
            + secret.map { home.url.appendingPathComponent($0) }
        for grant in grants {
            let trace = DirectoryAccessTrace()
            let access = TracingDirectoryAccessProvider(base: SystemDirectoryAccessProvider(), trace: trace)
            _ = try await ProjectWorkspaceScanner(
                roots: [grant], directoryAccess: access, homeDirectory: home.url
            ).scan()
            let opened = trace.entries.filter { entry in
                (entry.operation == .contents || entry.operation == .data)
                    && !Set(entry.url.pathComponents).isDisjoint(with: secret)
            }
            #expect(opened.isEmpty, "granting \(grant.path) opened \(opened.map(\.url.path))")
        }
    }

    @Test("a grant above home, or a linked path to it, never makes home a project")
    func grantAboveHome() async throws {
        let home = try TemporaryHome()
        try home.write("package.json", "{}")
        try home.write("Documents/taxes.pdf")
        try home.write("work/package.json", "{}")
        try FileManager.default.createSymbolicLink(
            at: home.base.appendingPathComponent("alias"), withDestinationURL: home.url
        )
        for grant in [home.base, home.base.deletingLastPathComponent(), home.base.appendingPathComponent("alias")] {
            let trace = DirectoryAccessTrace()
            let access = TracingDirectoryAccessProvider(base: SystemDirectoryAccessProvider(), trace: trace)
            let found = try await ProjectWorkspaceScanner(
                roots: [grant], directoryAccess: access, homeDirectory: home.url
            ).scan()
            #expect(!found.contains { $0.name == "home" || $0.name == "alias" }, "granting \(grant.path)")
            #expect(!trace.entries.contains { $0.url.path.contains("/Documents") }, "granting \(grant.path)")
        }
    }

    // MARK: - Gems, Cargo, App Store

    private func gems(_ home: TemporaryHome) async throws -> [Package] {
        try await GemScanner(homeDirectory: home.url, environment: .empty).scan()
            .filter { $0.qualifier?.hasPrefix(home.url.path) == true }
    }

    @Test("gems from every common Ruby setup are found once")
    func rubySetups() async throws {
        let home = try TemporaryHome()
        let folders = [
            ".local/share/gem/ruby/3.4.0", ".rvm/gems/ruby-3.4.1",
            ".asdf/installs/ruby/3.4.1/lib/ruby/gems/3.4.0",
            ".local/share/mise/installs/ruby/3.4.1/lib/ruby/gems/3.4.0",
            ".rubies/ruby-3.4.1/lib/ruby/gems/3.4.0",
            ".rbenv/versions/3.4.1/lib/ruby/gems/3.4.0",
        ]
        for (index, folder) in folders.enumerated() {
            try home.write("\(folder)/specifications/tool\(index)-1.0.0.gemspec")
        }
        try home.link(".local/share/mise/installs/ruby/3.4", to: ".local/share/mise/installs/ruby/3.4.1")
        let found = try await gems(home)
        #expect(found.map(\.name) == (0..<folders.count).map { "tool\($0)" })
        #expect(found.allSatisfy { $0.qualifier?.contains("/ruby/3.4/") == false })
    }

    @Test("gems that came with Ruby are told apart from installed ones")
    func bundledGems() async throws {
        let home = try TemporaryHome()
        let ruby = ".rbenv/versions/3.4.1/lib/ruby/gems/3.4.0/specifications"
        for gem in ["rbs-3.8.0", "test-unit-3.6.7", "jekyll-4.3.0", "iso-639-0.3.8"] {
            try home.write("\(ruby)/\(gem).gemspec")
        }
        try home.write(".gem/ruby/3.4.0/specifications/rake-13.3.0.gemspec")
        let found = try await gems(home)
        #expect(Set(found.filter(\.isExplicit).map(\.name)) == ["jekyll", "iso-639", "rake"])
        #expect(found.first { $0.name == "iso-639" }?.version == "0.3.8")
    }

    private func crates(_ home: TemporaryHome) async throws -> [Package] {
        try await CargoScanner(homeDirectory: home.url, environment: .empty).scan()
    }

    @Test("a sign-in in a Cargo Git address is never kept")
    func cargoSourceSignIn() async throws {
        let home = try TemporaryHome()
        try home.write(".cargo/.crates2.json", """
        {"installs":{
          "a 1.0.0 (git+https://bot:MARKER@github.com/corp/a#abc)":{"bins":["a"]},
          "b 1.0.0 (git+https://MARKER@github.com/corp/b?branch=x@y#abc)":{"bins":["b"]},
          "c 1.0.0 (git+ssh://git@github.com/corp/c#abc)":{"bins":["c"]}
        }}
        """)
        #expect(try await crates(home).map(\.qualifier) == [
            "git+https://github.com/corp/a#abc",
            "git+https://github.com/corp/b?branch=x@y#abc",
            "git+ssh://git@github.com/corp/c#abc",
        ])
    }

    @Test("Cargo crates of one name from two sources, and paths with brackets")
    func cargoKeys() async throws {
        let home = try TemporaryHome()
        try home.write(".cargo/.crates2.json", """
        {"installs":{
          "tool 1.0.0 (git+https://example.com/tool#abc)":{"bins":["t2"]},
          "tool 2.0.0 (registry+https://github.com/rust-lang/crates.io-index)":{"bins":["t1"]},
          "mine 0.1.0 (path+file:///Users/me/my (old) tool)":{"bins":["mine"]}
        }}
        """)
        let found = try await crates(home)
        #expect(Set(found.map(\.id)).count == 3)
        #expect(found.first { $0.version == "2.0.0" }?.id == "cargo::tool")
        #expect(found.first { $0.name == "mine" }?.qualifier == "path+file:///Users/me/my (old) tool")
    }

    @Test("Cargo's older record is used when it's the only one")
    func cargoLegacyRecord() async throws {
        let home = try TemporaryHome()
        try home.write(".cargo/bin/rg", "1234")
        try home.write(".cargo/bin/uutils", "12")
        try home.write(".cargo/.crates.toml", """
        [v1]
        "coreutils 0.1.0 (registry+https://github.com/rust-lang/crates.io-index)" = [
            "uutils",
        ]
        "ripgrep 14.1.0 (registry+https://github.com/rust-lang/crates.io-index)" = ["rg"]
        """)
        let found = try await crates(home)
        #expect(found.map(\.name) == ["coreutils", "ripgrep"])
        #expect(found.map(\.sizeBytes) == [2, 4])
    }

    @Test("a missing program file leaves the rest of the crate measured")
    func cargoMissingProgram() async throws {
        let home = try TemporaryHome()
        try home.write(".cargo/bin/one", "1234")
        try home.write(".cargo/.crates2.json", #"{"installs":{"pair 1.0.0 (registry+x)":{"bins":["one","two"]}}}"#)
        #expect(try await crates(home).first?.sizeBytes == 4)
    }

    @Test("App Store apps in subfolders and iPad apps are found")
    func appStoreLayouts() async throws {
        let home = try TemporaryHome()
        try home.write("Applications/Work/Tool.app/Contents/_MASReceipt/receipt")
        try home.write("Applications/Pad.app/Wrapper/iTunesMetadata.plist")
        try home.write("Applications/Pad.app/Wrapper/Pad.app/Info.plist", """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.pad</string>
        <key>CFBundleShortVersionString</key><string>3.2</string></dict></plist>
        """)
        try home.write("Applications/Other.app/Contents/Info.plist")
        let found = try await MasScanner(
            applicationDirectories: [home.url.appendingPathComponent("Applications")]
        ).scan()
        #expect(found.map(\.name) == ["Pad", "Tool"])
        #expect(found.first?.version == "3.2")
    }
}
