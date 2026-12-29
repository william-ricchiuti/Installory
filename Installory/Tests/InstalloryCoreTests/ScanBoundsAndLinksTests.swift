import Foundation
import Testing
@testable import InstalloryCore

/// Real folders on disk: large Python setups, links into personal folders, and
/// what stays the same between two scans.
@Suite("Scan limits, links and stable ids")
struct ScanBoundsAndLinksTests {
    private typealias TemporaryHome = ScannerRealFoldersTests.TemporaryHome

    private func pip(_ home: TemporaryHome, roots: [String] = []) -> PipScanner {
        PipScanner(discovery: PythonInterpreterDiscovery(
            homeDirectory: home.url,
            environment: .empty,
            projectVenvRoots: roots.map { home.url.appendingPathComponent($0) }
        ))
    }

    private func npm(_ home: TemporaryHome) -> NpmScanner {
        NpmScanner(homeDirectory: home.url, environment: .empty)
    }

    private func addPython(_ home: TemporaryHome, _ root: String, _ package: String, _ version: String = "1.0") throws {
        try home.write("\(root)/bin/python")
        try home.write(
            "\(root)/lib/python3.12/site-packages/\(package)-\(version).dist-info/METADATA",
            "Name: \(package)\nVersion: \(version)\nSummary: About \(package)\n"
        )
    }

    /// Only what was scanned inside the temporary home.
    private func names(_ packages: [Package], in home: TemporaryHome) -> [String] {
        packages.filter { $0.installPath?.path.hasPrefix(home.url.path) == true }.map(\.name).sorted()
    }

    // MARK: - Limits

    @Test("a used-up size budget stops link checks and file lists, not the packages")
    func spentBudget() async throws {
        let limits = DirectorySizeLimits(
            maxEntriesPerMeasurement: 10, maxBytesPerMeasurement: 1_000, maxDurationPerMeasurement: .seconds(10),
            maxEntriesPerScan: 1, maxBytesPerScan: 1_000, maxDurationPerScan: .seconds(10)
        )
        let home = try TemporaryHome()
        try home.write("folder/a")
        var sizer = BoundedDirectorySizer(directoryAccess: SystemDirectoryAccessProvider(), limits: limits)
        #expect(!sizer.isSpent)
        _ = try await sizer.measure([.tree(home.url.appendingPathComponent("folder"))])
        #expect(sizer.isSpent)

        let noTime = DirectorySizeLimits(
            maxEntriesPerMeasurement: 10, maxBytesPerMeasurement: 1_000, maxDurationPerMeasurement: .seconds(10),
            maxEntriesPerScan: 10, maxBytesPerScan: 1_000, maxDurationPerScan: .zero
        )
        let access = InMemoryDirectoryAccessProvider.make { b in
            for index in 0..<50 { b.addFile(at: URL(fileURLWithPath: "/lib/\(index)"), data: Data()) }
        }
        let trace = DirectoryAccessTrace()
        var slow = BoundedDirectorySizer(directoryAccess: TracingDirectoryAccessProvider(base: access, trace: trace), limits: noTime)
        let result = try await slow.measure(
            (0..<50).map { .file(URL(fileURLWithPath: "/lib/\($0)")) },
            constrainedTo: URL(fileURLWithPath: "/lib")
        )
        #expect(result == .incomplete(.scanTimeLimit))
        #expect(trace.entries.count < 10)

        // The files of one folder are checked for links once, together.
        let shared = DirectoryAccessTrace()
        var sizer2 = BoundedDirectorySizer(directoryAccess: TracingDirectoryAccessProvider(base: access, trace: shared))
        #expect(try await sizer2.measure(
            (0..<50).map { .file(URL(fileURLWithPath: "/lib/\($0)")) },
            constrainedTo: URL(fileURLWithPath: "/lib")
        ) == .complete(0))
        #expect(shared.entries.filter { $0.operation == .resolvingSymlinks }.count == 2)
    }

    // MARK: - Links into personal folders

    @Test("a version folder that is a link into Documents is not opened")
    func versionLinks() async throws {
        let home = try TemporaryHome()
        try addPython(home, ".pyenv/versions/3.12.1", "kept")
        try addPython(home, "Documents/web/.venv", "secret-plan")
        try home.link(".pyenv/versions/web", to: "Documents/web/.venv")
        try home.write("Documents/ruby/lib/ruby/gems/3.4.0/specifications/private-1.0.gemspec")
        try home.link(".rbenv/versions/mine", to: "Documents/ruby")
        #expect(names(try await pip(home).scan(), in: home) == ["kept"])
        let gems = try await GemScanner(homeDirectory: home.url, environment: .empty).scan()
        #expect(names(gems, in: home) == [])
    }

    @Test("a tool folder in Library doesn't open up the rest of Library")
    func libraryLinks() async throws {
        let home = try TemporaryHome()
        let global = "Library/pnpm/global/5/node_modules"
        try home.write("Library/pnpm/global/5/.pnpm/a/node_modules/tool/package.json", #"{"version":"2.0.0"}"#)
        try home.link("\(global)/tool", to: "Library/pnpm/global/5/.pnpm/a/node_modules/tool")
        try home.write("Library/Mobile Documents/com~apple~CloudDocs/draft/package.json", #"{"version":"9.9.9"}"#)
        try home.link("\(global)/draft", to: "Library/Mobile Documents/com~apple~CloudDocs/draft")
        let node = "node-versions/v22/installation/lib/node_modules"
        try home.write("Library/Application Support/Other/\(node)/hidden/package.json", #"{"version":"1.0.0"}"#)
        try home.link("Library/Application Support/fnm", to: "Library/Application Support/Other")
        let found = try await npm(home).scan().filter { $0.qualifier?.hasPrefix(home.url.path) == true }
        #expect(found.map(\.name).sorted() == ["draft", "tool"])
        #expect(found.first { $0.name == "tool" }?.version == "2.0.0")
        // Listed by the link's name only; nothing behind the link is read.
        #expect(found.first { $0.name == "draft" }?.version == "unknown")
    }

    @Test("AI tool and editor folders linked into Documents need Documents to be allowed")
    func linkedToolFolders() async throws {
        let home = try TemporaryHome()
        try home.write("Documents/dotfiles/claude/skills/plan/SKILL.md", "---\nname: plan\n---")
        try home.link(".claude", to: "Documents/dotfiles/claude")
        try home.addExtension("Documents/dotfiles/vscode/extensions", publisher: "a", name: "b", version: "1.0.0")
        try home.link(".vscode", to: "Documents/dotfiles/vscode")
        // Kept anywhere else, a linked folder is followed.
        try home.write("dotfiles/codex/skills/other/SKILL.md", "---\nname: other\n---")
        try home.link(".codex", to: "dotfiles/codex")

        func rows(granting grants: [URL]) async throws -> [String] {
            let scanners: [any PackageScanner] = [
                AgentSkillScanner(homeDirectory: home.url, environment: .empty, grantedURLs: grants),
                AgentCliScanner(homeDirectory: home.url, environment: .empty, grantedURLs: grants),
                EditorExtensionScanner(homeDirectory: home.url, environment: .empty, grantedURLs: grants),
            ]
            var names: [String] = []
            for scanner in scanners where await scanner.isAvailable() {
                names += try await scanner.scan().map(\.name)
            }
            return names.sorted()
        }
        #expect(try await rows(granting: [home.url]) == ["codex", "other"])
        #expect(try await rows(granting: [home.url, home.url.appendingPathComponent("Documents")])
            == ["a.b", "claude", "codex", "other", "plan"])
    }

    // MARK: - Two scans

    @Test("a Python or npm package keeps its id when only the id's spelling changes")
    func idsSurviveSpellingChanges() async throws {
        let home = try TemporaryHome()
        try addPython(home, ".pyenv/versions/3.12.1", "Foo_Bar", "2.0")
        try home.write(".npm-global/lib/node_modules/ts4/package.json", #"{"name":"typescript","version":"4.9.5"}"#)

        let python = try #require(try await pip(home).scan().first { $0.name == "Foo_Bar" })
        let node = try #require(try await npm(home).scan().first { $0.name == "ts4" })
        // As an earlier version stored them: another name for the interpreter, an
        // older release, and the name from package.json.
        let site = try #require(python.installPath).deletingLastPathComponent()
        func stored(_ id: String, _ package: Package, at path: URL?) -> Package {
            Package(
                id: id, manager: package.manager, qualifier: package.qualifier, name: package.name,
                version: "1.0", installPath: path, installedAt: nil, installedAtConfidence: .low,
                sizeBytes: nil, isExplicit: true, isReadOnly: false, dependencies: [], lastSeen: Date()
            )
        }
        let oldPython = stored("pip:/old/python3:foo-bar", python, at: site.appendingPathComponent("foo_bar-1.0.dist-info"))
        let oldNode = stored("npm:/old:typescript", node, at: node.installPath)

        let renamed = ScanCoordinator.keepingKnownIDs([python, node], from: [oldPython, oldNode])
        #expect(renamed.map(\.id) == [oldPython.id, oldNode.id])
        #expect(renamed.map(\.version) == ["2.0", "4.9.5"])
        #expect(renamed[0].qualifier == python.qualifier && renamed[0].summary == "About Foo_Bar")

        // Known under its own id, or the old id is taken: nothing changes.
        #expect(ScanCoordinator.keepingKnownIDs([python], from: [python, oldPython]) == [python])
        #expect(ScanCoordinator.keepingKnownIDs([node], from: []) == [node])

        // The whole way through a scan, and again on the next one.
        var known = [oldPython]
        for _ in 0..<2 {
            for await event in await ScanCoordinator(scanners: [pip(home)], lastKnown: known).scan() {
                if case let .allFinished(_, packages) = event { known = packages }
            }
            #expect(known.filter { $0.name == "Foo_Bar" }.map(\.id) == [oldPython.id])
        }
    }

    @Test("a package that can't be looked at stays for a month, not forever")
    func unseenPackagesAreLetGo() {
        let refusing = ScannerRealFoldersTests.RefusingProvider(refused: [URL(fileURLWithPath: "/Users/demo")])
        func seen(daysAgo: Double) -> Package {
            Package(
                id: "npm:\(daysAgo)", manager: .npm, qualifier: nil, name: "a", version: "1",
                installPath: URL(fileURLWithPath: "/Users/demo/.nvm/versions/node/v20/lib/node_modules/a"),
                installedAt: nil, installedAtConfidence: .low, sizeBytes: nil, isExplicit: true,
                isReadOnly: false, dependencies: [], lastSeen: Date().addingTimeInterval(-daysAgo * 86_400)
            )
        }
        let kept = ScanCoordinator.packagesToKeep(
            from: [seen(daysAgo: 2), seen(daysAgo: 31)], afterFinding: [], directoryAccess: refusing
        )
        #expect(kept.map(\.id) == ["npm:2.0"])
    }

    // MARK: - Records

    @Test("a folder pip left behind, and a second spelling, aren't more packages")
    func leftoverRecords() async throws {
        let home = try TemporaryHome()
        let root = ".pyenv/versions/3.12.1"
        try addPython(home, root, "foo-bar", "2.0")
        try home.write("\(root)/lib/python3.12/site-packages/Foo_Bar.egg-info/PKG-INFO", "Name: Foo_Bar\nVersion: 1.0\n")
        try home.write("\(root)/lib/python3.12/site-packages/~umpy-1.0.dist-info/METADATA", "Name: numpy\nVersion: 1.0\n")
        let found = try await pip(home).scan().filter { $0.installPath?.path.hasPrefix(home.url.path) == true }
        #expect(found.map { "\($0.name) \($0.version)" } == ["foo-bar 2.0"])
    }

    @Test("a package's own description is passed on, and an odd one is ignored")
    func summaries() async throws {
        let home = try TemporaryHome()
        try home.write(".npm-global/lib/node_modules/good/package.json", #"{"version":"1.0.0","description":"Does good"}"#)
        try home.write(".npm-global/lib/node_modules/odd/package.json", #"{"version":"1.0.0","description":["x"]}"#)
        let found = try await npm(home).scan().filter { $0.qualifier?.hasPrefix(home.url.path) == true }
        #expect(found.map(\.name) == ["good", "odd"])
        #expect(found.map(\.summary) == ["Does good", nil])

        try home.write(".local/pipx/venvs/black/lib/python3.12/site-packages/black-25.1.0.dist-info/METADATA",
                       "Name: black\nVersion: 25.1.0\nSummary: The formatter\n")
        let tools = try await PipxScanner(homeDirectory: home.url, environment: .empty).scan()
        #expect(tools.map(\.summary) == ["The formatter"])
    }

    @Test("one Node setup of each kind lists every global once")
    func nodeManagersSideBySide() async throws {
        let home = try TemporaryHome()
        for folder in [
            ".nvm/versions/node/v20.1.0/lib/node_modules",
            ".local/share/fnm/node-versions/v22.2.0/installation/lib/node_modules",
            ".volta/tools/image/node/22.3.0/lib/node_modules",
            ".volta/tools/image/packages/eslint/lib/node_modules",
        ] {
            try home.write("\(folder)/eslint/package.json", #"{"name":"eslint","version":"9.0.0"}"#)
        }
        // fnm's `default` alias and nvm's link lead to a version already listed.
        try home.link(".local/share/fnm/node-versions/current", to: ".local/share/fnm/node-versions/v22.2.0")
        let found = try await npm(home).scan().filter { $0.qualifier?.hasPrefix(home.url.path) == true }
        #expect(found.count == 4)
        let paths: [String] = found.compactMap { $0.installPath?.resolvingSymlinksInPath().path }
        #expect(Set(paths).count == 4)
    }
}
