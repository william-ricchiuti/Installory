import Foundation
import Testing
@testable import InstalloryCore

#if os(macOS) || os(Linux)
/// Runs generated scripts for real, against stand-in package managers in a temporary
/// folder. Comparing text can't show whether the shell notices a failed command.
/// Shells that aren't installed are skipped.
@Suite("Generated scripts, executed")
struct ScriptExecutionTests {
    static let shells = ["/bin/bash", "/bin/zsh", "/usr/bin/zsh"]
        .filter { FileManager.default.isExecutableFile(atPath: $0) }

    /// A throwaway home folder with fake managers. Each one writes its name and
    /// arguments to `log`, and fails when an argument is listed in `FAIL`.
    private final class Sandbox {
        let root: URL
        var bin: URL { root.appendingPathComponent("bin") }
        var home: URL { root.appendingPathComponent("home dir") }
        private var logFile: URL { root.appendingPathComponent("log") }

        init(managers: [String] = ["brew", "npm", "cargo", "pipx", "uv", "gem", "code"]) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("installory-run-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            for manager in managers { try addTool("bin/\(manager)") }
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func addTool(_ path: String, body: String? = nil) throws {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let fake = """
            echo "$(basename "$0") $*" >> "\(logFile.path)"
            for word in "$@"; do case " $FAIL " in *" $word "*) exit 3;; esac; done
            exit 0
            """
            try "#!/bin/bash\n\(body ?? fake)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }

        func makeFolder(_ path: String, marker: String) throws -> URL {
            let folder = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try marker.write(to: folder.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
            return folder
        }

        var log: [String] {
            ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        func run(_ shell: String, _ script: String, failing: String = "") throws -> (status: Int32, output: String) {
            try? FileManager.default.removeItem(at: logFile)
            let file = root.appendingPathComponent("script.sh")
            try script.write(to: file, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = [file.path]
            process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "HOME": home.path, "FAIL": failing]
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
    }

    private func package(
        _ manager: PackageManager, _ name: String, qualifier: String? = nil,
        path: String? = nil, version: String = "1.0.0", id: String? = nil
    ) -> Package {
        Package(
            id: id ?? "\(manager.rawValue):\(qualifier ?? ""):\(name)", manager: manager, qualifier: qualifier,
            name: name, version: version, installPath: path.map { URL(fileURLWithPath: $0) },
            installedAt: nil, installedAtConfidence: .unknown, sizeBytes: nil, isExplicit: true,
            isReadOnly: false, dependencies: [], lastSeen: Date(timeIntervalSince1970: 1_710_000_000)
        )
    }

    private func missing(_ manager: PackageManager, _ name: String, _ qualifier: String? = nil) -> MissingPackage {
        MissingPackage(
            manager: manager,
            package: SnapshotPackage(name: name, version: "1.0.0", qualifier: qualifier, isExplicit: true)
        )
    }

    @Test("one failed removal is named, the rest still run, and the script fails", arguments: shells)
    func cleanupReportsEachFailure(shell: String) throws {
        let box = try Sandbox()
        let script = ScriptGenerator().generate(packages: [
            package(.brew, "aaa"), package(.brew, "bbb"), package(.brew, "ccc"), package(.cargo, "ddd"),
        ]).scriptText
        let result = try box.run(shell, script, failing: "aaa bbb")
        #expect(result.status == 1)
        #expect(box.log == ["brew uninstall aaa", "brew uninstall bbb", "brew uninstall ccc", "cargo uninstall ddd"])
        #expect(result.output.contains("These steps failed:\n  Homebrew Formulae: aaa\n  Homebrew Formulae: bbb\n"))
        #expect(!result.output.contains("Done."))

        let clean = try box.run(shell, script)
        #expect(clean.status == 0)
        #expect(clean.output.hasSuffix("Done.\n"))
    }

    @Test("one failed reinstall doesn't stop the ones after it", arguments: shells)
    func restoreCarriesOn(shell: String) throws {
        let box = try Sandbox()
        let script = ReinstallScriptGenerator().generate(missing: [
            missing(.brew, "jq"),
            missing(.pip, "requests", "/nowhere/versions/3.12.1/bin/python3.12"),
            missing(.npm, "eslint", "/nowhere/node/v18/lib/node_modules"),
            missing(.cargo, "ripgrep", "registry+https://github.com/rust-lang/crates.io-index"),
        ]).scriptText
        let result = try box.run(shell, script)
        #expect(result.status == 1)
        #expect(box.log == ["brew install jq", "cargo install ripgrep --version 1.0.0"])
        #expect(result.output.contains("pip (interpreter: /nowhere/versions/3.12.1/bin/python3.12): requests"))
        #expect(result.output.contains("npm (global: /nowhere/node/v18/lib/node_modules): eslint"))
        #expect(!FileManager.default.fileExists(atPath: "/nowhere"))
    }

    @Test("Homebrew never removes packages that aren't in the script", arguments: shells)
    func autoremoveIsOff(shell: String) throws {
        let box = try Sandbox(managers: [])
        try box.addTool("bin/brew", body: #"echo "autoremove off: $HOMEBREW_NO_AUTOREMOVE""#)
        for manager in [PackageManager.brew, .brewCask] {
            let result = try box.run(shell, ScriptGenerator().generate(packages: [package(manager, "prettier")]).scriptText)
            #expect(result.output.contains("autoremove off: 1"))
            let command = try #require(ScriptGenerator().removalCommand(for: package(manager, "prettier")))
            #expect(try box.run(shell, command).output == "autoremove off: 1\n")
        }
    }

    @Test("npm runs with the Node it belongs to, not the first one on PATH", arguments: shells)
    func npmUsesItsOwnNode(shell: String) throws {
        let box = try Sandbox(managers: [])
        // Like the real npm: a script started by whichever `node` comes first on PATH.
        try box.addTool("bin/node", body: "echo WRONG NODE")
        for version in ["v20 a", "v22"] {
            try box.addTool("\(version)/bin/node", body: #"shift; echo "node \#(version): $*""#)
            try "#!/usr/bin/env node\n".write(
                to: box.root.appendingPathComponent("\(version)/bin/npm"), atomically: true, encoding: .utf8
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: box.root.appendingPathComponent("\(version)/bin/npm").path
            )
        }
        let prefix = box.root.appendingPathComponent("v20 a").path
        let row = package(.npm, "cowsay", qualifier: prefix + "/lib/node_modules")
        let removal = try box.run(shell, ScriptGenerator().generate(packages: [row]).scriptText)
        #expect(removal.output.contains("node v20 a: uninstall -g cowsay --prefix \(prefix)\n"))
        #expect(!removal.output.contains("WRONG NODE"))
        let restore = try box.run(shell, ReinstallScriptGenerator().generate(removing: [row]).scriptText)
        #expect(restore.output.contains("node v20 a: install -g cowsay@1.0.0 --prefix \(prefix)\n"))
        #expect(!restore.output.contains("WRONG NODE"))
    }

    @Test("undo brings back everything Move to Trash moved", arguments: shells)
    func trashRoundTrip(shell: String) throws {
        let box = try Sandbox()
        let skills = box.home.appendingPathComponent(".claude/skills").path
        let other = box.home.appendingPathComponent(".codex/skills").path
        let extensions = box.home.appendingPathComponent(".vscode/extensions").path
        let folders = try [
            box.makeFolder(".claude/skills/it's $(touch HIT)", marker: "one"),
            box.makeFolder(".claude/skills/Review", marker: "two"),
            box.makeFolder(".codex/skills/review", marker: "three"),
            box.makeFolder(".vscode/extensions/ms-python.python-1.0.0", marker: "four"),
            box.makeFolder(".vscode/extensions/other.python-1.0.0", marker: "five"),
        ].map(\.path)
        // The two extensions share an id, as rows saved by older versions do.
        let rows = [
            package(.agentSkill, "it's", qualifier: skills, path: folders[0]),
            package(.agentSkill, "Review", qualifier: skills, path: folders[1]),
            package(.agentSkill, "review", qualifier: other, path: folders[2]),
            package(.editorExtension, "python", qualifier: extensions, path: folders[3], id: "x"),
            package(.editorExtension, "python", qualifier: extensions, path: folders[4], id: "x"),
        ]
        let cleanup = ScriptGenerator().generate(packages: rows, strategy: .trash)
        let moved = Set(cleanup.trashDestinations.values.map { $0.lowercased() })
        #expect(moved.count == 5, "names must differ on a disk that ignores case")

        #expect(try box.run(shell, cleanup.scriptText).status == 0)
        for folder in folders { #expect(!FileManager.default.fileExists(atPath: folder), "\(folder)") }

        let undo = ReinstallScriptGenerator().generate(removing: rows, cleanup: cleanup)
        let result = try box.run(shell, undo.scriptText)
        #expect(result.status == 0, "\(result.output)")
        let markers = try folders.map { try String(contentsOfFile: $0 + "/marker", encoding: .utf8) }
        #expect(markers == ["one", "two", "three", "four", "five"])

        // Running undo again must not nest or overwrite anything.
        #expect(try box.run(shell, undo.scriptText).status == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folders[1]) == ["marker"])
    }

    @Test("what can't be put back is named when the script runs", arguments: shells)
    func unrestorableItemsAreNamed(shell: String) throws {
        let box = try Sandbox()
        let result = try box.run(shell, ReinstallScriptGenerator().generate(missing: [
            missing(.uv, "ruff", "/Users/x/.local/share/uv/tools/ruff"),
            missing(.agentSkill, "pdf", "/Users/x/.claude/skills"),
            missing(.pip, "certifi", "/opt/homebrew/opt/python@3.13/bin/python3.13"),
            missing(.brew, "-rf"),
        ]).scriptText)
        #expect(result.status == 0)
        #expect(box.log.isEmpty)
        for name in ["ruff", "pdf", "certifi", "-rf"] {
            #expect(result.output.contains("Not restored: \(name) 1.0.0"), "\(name)")
        }
    }

    // MARK: - Pasting

    @Test("the text for the clipboard runs the script in every shell", arguments: shells)
    func pasteableTextRuns(shell: String) throws {
        let box = try Sandbox()
        let script = ScriptGenerator().generate(packages: [package(.brew, "it's"), package(.cargo, "ddd")])
        let result = try box.run(shell, script.pasteableText, failing: "ddd")
        #expect(box.log == ["brew uninstall it's", "cargo uninstall ddd"])
        #expect(result.status == 1)
        #expect(result.output.contains("These steps failed:\n  Cargo (Rust): ddd\n"))
    }

    @Test("a name with line breaks can't end the pasted block early", arguments: shells)
    func pasteMarkerIsUnique(shell: String) throws {
        let box = try Sandbox()
        let name = "a\nINSTALLORY_END\necho HIT\nINSTALLORY_END_2\necho HIT"
        let script = ScriptGenerator().generate(packages: [package(.brew, name)])
        #expect(script.pasteableText.hasSuffix("\nINSTALLORY_END_3\n"))
        let result = try box.run(shell, script.pasteableText)
        #expect(result.status == 0)
        #expect(!result.output.split(separator: "\n").contains("HIT"))
    }
}
#endif
