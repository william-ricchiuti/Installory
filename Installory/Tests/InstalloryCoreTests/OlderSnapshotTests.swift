import Foundation
import GRDB
import Testing
@testable import InstalloryCore

/// Lists saved by 1.6.1, read by later versions.
@Suite("Snapshots and setup files from older versions")
struct OlderSnapshotTests {
    private let vscode = "/Users/anna/.vscode/extensions"
    private let cursor = "/Users/anna/.cursor/extensions"

    private func recorded(_ name: String, _ version: String, _ qualifier: String?) -> SnapshotPackage {
        SnapshotPackage(name: name, version: version, qualifier: qualifier, isExplicit: true)
    }

    private func live(
        _ name: String,
        _ version: String,
        _ qualifier: String?,
        manager: PackageManager = .editorExtension
    ) -> Package {
        Package(
            id: "\(manager.rawValue):\(qualifier ?? ""):\(name)",
            manager: manager, qualifier: qualifier, name: name, version: version,
            installPath: nil, installedAt: nil, installedAtConfidence: .low, sizeBytes: nil,
            isExplicit: true, isReadOnly: false, dependencies: [], artifactPaths: nil,
            lastSeen: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private func snapshot(_ managers: [PackageManager: [SnapshotPackage]]) -> Snapshot {
        Snapshot(id: UUID(), createdAt: Date(timeIntervalSince1970: 1_700_000_000), reason: .manual,
                 note: nil, payload: SnapshotPayload(managers: managers))
    }

    // MARK: - Editor extensions recorded without their publisher

    @Test("an extension recorded without its publisher is the same extension")
    func extensionGainsPublisher() {
        let old = snapshot([.editorExtension: [
            recorded("python", "2024.1", vscode), recorded("go", "0.40", vscode), recorded("vim", "1.0", vscode),
        ]])
        let now = [
            live("ms-python.python", "2024.1", vscode), live("golang.Go", "0.41", vscode),
            live("esbenp.prettier-vscode", "10.0", vscode),
        ]
        let changes = snapshotChanges(from: old, to: now)
        #expect(changes.added.map(\.name) == ["esbenp.prettier-vscode"])
        #expect(changes.removed.map(\.package.name) == ["vim"])
        #expect(changes.versionChanged.map(\.name) == ["golang.Go"])
        #expect(changes.versionChanged.first?.oldVersion == "0.40")
        #expect(snapshotDiff(snapshot: old, livePackages: now).map(\.package.name) == ["vim"])
    }

    @Test("the same name in another editor, or from a second publisher, is another extension")
    func publishersAndEditorsStayApart() {
        let old = snapshot([.editorExtension: [recorded("python", "2024.1", vscode)]])
        let now = [
            live("anysphere.python", "1.0", vscode), live("ms-python.python", "2024.1", vscode),
            live("ms-python.python", "2024.1", cursor),
        ]
        let changes = snapshotChanges(from: old, to: now)
        #expect(changes.removed.isEmpty)
        #expect(changes.versionChanged.isEmpty)
        #expect(Set(changes.added.map(\.id)) == [now[0].id, now[2].id])

        // Two were recorded and one of them is gone.
        let both = snapshot([.editorExtension: [recorded("python", "1.0", vscode), recorded("python", "2024.1", vscode)]])
        let one = snapshotChanges(from: both, to: [now[1]])
        #expect(one.added.isEmpty)
        #expect(one.versionChanged.isEmpty)
        #expect(one.removed.map(\.package.version) == ["1.0"])
    }

    @Test("a list with full names never lends one publisher's extension to another")
    func fullNamesAreComparedAsTheyAre() {
        let old = snapshot([.editorExtension: [recorded("ms-python.python", "2024.1", vscode)]])
        let changes = snapshotChanges(from: old, to: [live("anysphere.python", "1.0", vscode)])
        #expect(changes.added.map(\.name) == ["anysphere.python"])
        #expect(changes.removed.map(\.package.name) == ["ms-python.python"])

        // The live one is already taken by its full name.
        let mixed = snapshot([.editorExtension: [recorded("ms-python.python", "2024.1", vscode), recorded("python", "1.0", vscode)]])
        let mixedChanges = snapshotChanges(from: mixed, to: [live("ms-python.python", "2024.1", vscode)])
        #expect(mixedChanges.removed.map(\.package.name) == ["python"])
        #expect(mixedChanges.versionChanged.isEmpty)
    }

    @Test("a setup file from another Mac matches extensions without a publisher too")
    func setupFileExtensions() {
        let setup = SnapshotPayload(managers: [.editorExtension: [
            recorded("python", "2024.1", "/Users/ben/.vscode/extensions"),
            recorded("go", "0.40", "/Users/ben/.vscode/extensions"),
        ]])
        let changes = Baseline.changes(from: setup, to: [
            live("ms-python.python", "2024.1", vscode), live("golang.go", "0.41", vscode),
        ])
        #expect(changes.added.isEmpty)
        #expect(changes.removed.isEmpty)
        #expect(changes.versionChanged.map(\.name) == ["golang.go"])
    }

    // MARK: - pnpm and Bun from another Mac

    @Test("a pnpm or Bun package from another Mac is put back with pnpm or Bun")
    func pnpmAndBunKeepTheirManager() {
        let setup = SnapshotPayload(managers: [.npm: [
            recorded("vercel", "39.0.0", "/Users/ben/Library/pnpm/global/5/node_modules"),
            recorded("elysia", "1.2.0", "/Users/ben/.bun/install/global/node_modules"),
            recorded("typescript", "5.6.0", "/Users/ben/.nvm/versions/node/v22.0.0/lib/node_modules"),
        ]])
        let missing = Baseline.missing(from: setup, to: [])
        for onAnotherMac in [false, true] {
            let script = ReinstallScriptGenerator().generate(missing: missing, onAnotherMac: onAnotherMac).scriptText
            #expect(script.contains("pnpm add -g vercel@39.0.0"))
            #expect(script.contains("bun add -g elysia@1.2.0"))
            #expect(script.contains("npm install -g typescript@5.6.0"))
            #expect(!script.contains("npm install -g vercel"))
            #expect(!script.contains("npm install -g elysia"))
        }
    }

    // MARK: - Sign-ins in Cargo addresses

    private let secret = "s3cretvalue"

    @Test("a restore script leaves out the sign-in from a Cargo address")
    func restoreScriptHasNoSignIn() {
        let missing = [
            "git+https://anna:\(secret)@git.example/tools?branch=main#0123abcd",
            "registry+https://\(secret)@crates.example/index",
            "sparse+https://anna:\(secret)@crates.example/index/",
            "unknown+https://anna:\(secret)@crates.example/index",
        ].enumerated().map { index, address in
            MissingPackage(manager: .cargo, package: recorded("tool\(index)", "1.0.0", address))
        }
        let script = ReinstallScriptGenerator().generate(missing: missing).scriptText
        #expect(!script.contains(secret))
        #expect(script.contains("cargo install --git https://git.example/tools --rev 0123abcd tool0"))
        #expect(script.contains("--index https://crates.example/index"))
        #expect(script.contains("--index sparse+https://crates.example/index/"))
    }

    @Test("the upgrade takes sign-ins out of saved snapshots and leaves the rest alone")
    func upgradeCleansSnapshots() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("installory-older-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let withSignIn = """
        {"cargo":[{"name":"tool","version":"1.0.0","qualifier":"git+https:\\/\\/anna:\(secret)@git.example\\/tools#0123abcd","isExplicit":true}],
         "npm":[{"name":"@scope\\/cli","version":"2.0.0","isExplicit":false}],
         "future":[{"name":"x","extra":7}]}
        """
        let untouched = [
            "{ \"cargo\" : [ {\"name\":\"t\",\"version\":\"1\",\"qualifier\":\"git+ssh:\\/\\/git@git.example\\/t\",\"isExplicit\":true} ] }",
            "{\"cargo\":[{\"name\": broken @",
            "[\"@\"]",
        ]
        let ids = (0..<4).map { _ in UUID().uuidString }
        do {
            let pool = try DatabasePool(path: folder.appendingPathComponent("installory.db").path)
            try Migrations.makeMigrator().migrate(pool, upTo: "v6_redact_stored_history")
            try await pool.write { db in
                for (id, payload) in zip(ids, [withSignIn] + untouched) {
                    try db.execute(
                        sql: "INSERT INTO snapshots VALUES (?, 1700000000, 'manual', 'my note', ?)",
                        arguments: [id, payload]
                    )
                }
                try db.execute(sql: "INSERT INTO snapshots VALUES ('odd', 1, 'manual', NULL, x'ff40')")
            }
            try pool.close()
        }

        let database = try Database(directory: folder)
        let snapshot = try #require(try await database.pool.read { try Snapshot.fetchOne($0, key: ids[0]) })
        #expect(snapshot.note == "my note")
        #expect(snapshot.payload.managers[.cargo]?.first?.qualifier == "git+https://git.example/tools#0123abcd")
        #expect(snapshot.payload.managers[.cargo]?.first?.isExplicit == true)
        #expect(snapshot.payload.managers[.npm]?.first?.name == "@scope/cli")
        #expect(snapshot.payload.managers[.npm]?.first?.isExplicit == false)
        let stored = try await database.pool.read { db in
            try ids.map { try String.fetchOne(db, sql: "SELECT payload FROM snapshots WHERE id = ?", arguments: [$0]) }
        }
        #expect(stored[0]?.contains("\"future\"") == true)
        #expect(Array(stored.dropFirst()) == untouched)

        // Not in free space or the journal either.
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            #expect(try Data(contentsOf: file).range(of: Data(secret.utf8)) == nil)
        }
    }
}
