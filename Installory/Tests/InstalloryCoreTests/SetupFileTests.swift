import Foundation
import Testing
@testable import InstalloryCore

@Suite("Saved setup file")
struct SetupFileTests {
    private let savedAt = Date(timeIntervalSince1970: 1_771_624_907)
    private let anna = URL(fileURLWithPath: "/Users/anna")
    private let ben = URL(fileURLWithPath: "/Users/ben")

    private func package(
        _ manager: PackageManager,
        _ name: String,
        at qualifier: String? = nil,
        version: String = "1.0.0"
    ) -> Package {
        Package(
            id: "\(manager.rawValue):\(qualifier ?? ""):\(name):\(version)",
            manager: manager, qualifier: qualifier, name: name, version: version,
            installPath: nil, installedAt: savedAt, installedAtConfidence: .medium,
            sizeBytes: 10, isExplicit: true, isReadOnly: false, dependencies: ["dep"], lastSeen: savedAt
        )
    }

    private var inventory: [Package] {
        [
            package(.brew, "jq"),
            package(.pip, "black", at: "/Users/anna/.pyenv/versions/3.12.4/bin/python"),
            package(.npm, "typescript", at: "/usr/local/lib/node_modules", version: "5.4.0"),
            package(.gem, "rails", at: "/Library/Ruby/Gems/2.6.0/specifications", version: "7.0.0"),
            package(.agentSkill, "pdf", at: "/Users/anna/.claude/skills"),
        ]
    }

    // MARK: - Round trips

    @Test("A saved setup opened on the same Mac shows no differences")
    func setupFileRoundTrip() throws {
        let data = try Baseline.fileContents(for: inventory, savedAt: savedAt, homeDirectory: anna)
        let payload = try Baseline.decode(data, homeDirectory: anna)
        #expect(Baseline.changes(from: payload, to: inventory).isEmpty)
        #expect(payload.managers[.pip]?.first?.qualifier == "/Users/anna/.pyenv/versions/3.12.4/bin/python")
    }

    @Test("A JSON inventory export can be opened as a saved setup")
    func inventoryExportIsAccepted() throws {
        let json = InventoryExporter().export(inventory, format: .json)
        let payload = try Baseline.decode(Data(json.utf8))
        #expect(Baseline.changes(from: payload, to: inventory).isEmpty)
    }

    @Test("A bare snapshot payload and a whole snapshot still open")
    func olderShapesAreAccepted() throws {
        let snapshot = Snapshot(
            id: UUID(), createdAt: savedAt, reason: .manual, note: nil,
            payload: SnapshotPayload(packages: inventory)
        )
        for data in [try JSONEncoder().encode(snapshot.payload), try JSONEncoder().encode(snapshot)] {
            #expect(Baseline.changes(from: try Baseline.decode(data), to: inventory).isEmpty)
        }
    }

    @Test("A setup file is read from disk")
    func loadsFromDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("setup-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Baseline.fileContents(for: inventory).write(to: url)
        #expect(Baseline.changes(from: try Baseline.load(contentsOf: url), to: inventory).isEmpty)
    }

    // MARK: - What the file holds

    @Test("The file carries neither the account name nor sign-in details, and is the same every time")
    func fileContentsArePrivateAndStable() throws {
        let marker = "marker" + "value"
        let packages = inventory + [package(.cargo, "t", at: "git+https://bot:\(marker)@git.example.com/t")]
        let data = try Baseline.fileContents(for: packages, savedAt: savedAt, homeDirectory: anna)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("anna"))
        #expect(!text.contains(marker))
        #expect(text.contains("\"~/.claude/skills\""))
        #expect(try Baseline.fileContents(for: packages.reversed(), savedAt: savedAt, homeDirectory: anna) == data)
    }

    // MARK: - Files that aren't setups

    @Test("Other files are refused with a reason", arguments: [
        ("not json", SetupFileError.notJSON),
        ("", .notJSON),
        ("[]", .empty),
        ("{}", .empty),
        (#"{"brew": []}"#, .empty),
        (#"{"name": "my-app", "version": "1.0.0", "dependencies": {"react": "^19"}}"#, .notASetup),
        (#"{"foo": [1]}"#, .notASetup),
        (#"{"npm": {"registry": "x"}}"#, .notASetup),
        (#"{"payload": {"foo": 1}}"#, .notASetup),
        (#"[1, 2]"#, .notASetup),
        (#"[{"name": "x", "version": "1"}]"#, .notASetup),
        (#"[{"manager": "later-manager", "name": "x", "version": "1"}]"#, .notASetup),
        (#"{"format": "installory-setup", "version": 2, "managers": []}"#, .newerVersion),
        (#"{"format": "installory-setup", "version": 1}"#, .notASetup),
        (#"{"format": "installory-setup", "version": 1, "managers": {}}"#, .empty),
    ])
    func otherFilesAreRefused(text: String, expected: SetupFileError) {
        #expect(throws: expected) { try Baseline.decode(Data(text.utf8)) }
        #expect(expected.localizedDescription == expected.errorDescription)
    }

    @Test("Managers from a later version are skipped, the rest is used")
    func unknownManagersAreSkipped() throws {
        let export = #"[{"manager": "later", "name": "x", "version": "1"}, {"manager": "brew", "name": "jq", "version": "1.0.0"}]"#
        let setup = #"{"format": "installory-setup", "version": 1, "managers": {"later": {"a": 1}, "brew": [{"name": "jq", "version": "1.0.0", "isExplicit": true}]}}"#
        for text in [export, setup] {
            let payload = try Baseline.decode(Data(text.utf8))
            #expect(payload.managers.keys.map(\.rawValue) == ["brew"])
        }
    }

    // MARK: - Comparing two Macs

    @Test("The same packages at another Mac's locations are not differences")
    func otherMacsLocationsMatch() throws {
        let data = try Baseline.fileContents(for: inventory, savedAt: savedAt, homeDirectory: anna)
        let here = [
            package(.brew, "jq"),
            package(.pip, "black", at: "/opt/homebrew/bin/python3.13"),
            package(.npm, "typescript", at: "/opt/homebrew/lib/node_modules", version: "5.4.0"),
            package(.gem, "rails", at: "/opt/homebrew/lib/ruby/gems/3.4.0/specifications", version: "7.0.0"),
            package(.agentSkill, "pdf", at: "/Users/ben/.claude/skills"),
        ]
        #expect(Baseline.changes(from: try Baseline.decode(data, homeDirectory: ben), to: here).isEmpty)
        // Also from an inventory export, which holds the other Mac's full paths.
        let export = InventoryExporter().export(inventory, format: .json)
        #expect(Baseline.changes(from: try Baseline.decode(Data(export.utf8)), to: here).isEmpty)
    }

    @Test("Another version at another location is a version difference")
    func versionDifferenceAcrossLocations() {
        let setup = SnapshotPayload(packages: [package(.npm, "typescript", at: "/usr/local/lib/node_modules", version: "5.4.0")])
        let here = [package(.npm, "typescript", at: "/opt/homebrew/lib/node_modules", version: "5.9.0")]
        let changes = Baseline.changes(from: setup, to: here)
        #expect(changes.added.isEmpty && changes.removed.isEmpty)
        #expect(changes.versionChanged.map(\.oldVersion) == ["5.4.0"])
        #expect(changes.versionChanged.map(\.newVersion) == ["5.9.0"])
    }

    @Test("A skill installed for another agent is still a difference")
    func skillsBelongToTheirAgent() {
        let setup = SnapshotPayload(packages: [package(.agentSkill, "pdf", at: "/Users/anna/.claude/skills")])
        let changes = Baseline.changes(from: setup, to: [package(.agentSkill, "pdf", at: "/Users/ben/.codex/skills")])
        #expect(changes.added.count == 1)
        #expect(changes.removed.count == 1)
    }

    @Test("A reinstall script for this Mac doesn't use the other Mac's paths")
    func missingPackagesDropForeignLocations() {
        let setup = SnapshotPayload(packages: [
            package(.pip, "rich", at: "/Users/anna/.pyenv/versions/3.9.1/bin/python", version: "13.9.0"),
            package(.pip, "rich", at: "/Users/anna/.pyenv/versions/3.12.4/bin/python", version: "13.10.0"),
            package(.npm, "prettier", at: "/usr/local/lib/node_modules"),
            package(.npm, "eslint", at: "/opt/homebrew/lib/node_modules"),
        ])
        let missing = Baseline.missing(from: setup, to: [package(.npm, "npm", at: "/opt/homebrew/lib/node_modules")])
        let script = ReinstallScriptGenerator().generate(missing: missing).scriptText
        #expect(missing.count == 3)
        #expect(missing.first { $0.package.name == "rich" }?.package.version == "13.10.0")
        #expect(!script.contains("/Users/anna"))
        #expect(!script.contains("/usr/local/bin/npm"))
        // A location this Mac does have is kept.
        #expect(script.contains("/opt/homebrew/bin/npm"))
    }
}
