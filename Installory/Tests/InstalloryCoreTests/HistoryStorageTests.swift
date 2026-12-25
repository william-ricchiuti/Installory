import Foundation
import GRDB
import Testing
@testable import InstalloryCore

/// Keeping, cleaning and erasing stored Install History.
@Suite("Install History storage")
struct HistoryStorageTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let marker = "Zq7hunterZq7"

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("installory-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Every byte SQLite left on disk for this database.
    private func fileText(in folder: URL) throws -> String {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) }
            .joined()
    }

    private func evidence(
        installedAt: Date? = nil,
        claudeAt: Date? = nil,
        shellAt: Date? = nil,
        sessionId: String = "s1"
    ) -> ProvenanceEvidence {
        ProvenanceEvidence(
            packageId: "brew::jq",
            fsInstallTime: installedAt ?? t0,
            fsInstallTimeSource: nil,
            installCommand: shellAt.map { .init(timestamp: $0, command: "brew install jq", shell: .zsh, cwd: nil) },
            claudeCodeContext: claudeAt.map {
                .init(sessionId: sessionId, projectPath: "~/p", sessionSummary: nil, firstUserMessage: nil,
                      bashInvocation: "brew install jq", timestamp: $0)
            },
            nearbyProjects: [],
            coInstalledWithin1h: [],
            overallConfidence: .high,
            collectedAt: t0
        )
    }

    // MARK: - Keeping what was found

    @Test("credit survives the log being deleted, until the package is installed again")
    func creditSurvivesDeletedLog() {
        let known = ["brew::jq": evidence(claudeAt: t0 - 10)]
        let gone = ProvenanceCollectionOutcome(evidence: [evidence()], isComplete: true)
        #expect(gone.merged(with: known)[0].claudeCodeContext != nil)

        let reinstalled = ProvenanceCollectionOutcome(evidence: [evidence(installedAt: t0 + 86_400)], isComplete: true)
        #expect(reinstalled.merged(with: known)[0].claudeCodeContext == nil)
    }

    @Test("a closer command replaces earlier credit; a further one doesn't")
    func closerCommandReplaces() {
        let known = ["brew::jq": evidence(claudeAt: t0 - 100)]
        let closer = ProvenanceCollectionOutcome(evidence: [evidence(shellAt: t0 - 2)], isComplete: true).merged(with: known)
        #expect(closer[0].claudeCodeContext == nil)
        #expect(closer[0].installCommand != nil)
        let further = ProvenanceCollectionOutcome(evidence: [evidence(shellAt: t0 - 900)], isComplete: true).merged(with: known)
        #expect(further[0].claudeCodeContext != nil)
        #expect(further[0].installCommand == nil)
    }

    @Test("when old evidence names two agents, the closer one is shown")
    func closerAgentIsShown() {
        var stored = evidence(claudeAt: t0 + 3_000)
        stored = ProvenanceEvidence(
            packageId: stored.packageId, fsInstallTime: t0, fsInstallTimeSource: nil, installCommand: nil,
            claudeCodeContext: stored.claudeCodeContext,
            codexContext: .init(sessionId: "c", projectPath: "~/p", sessionSummary: nil, firstUserMessage: nil,
                                bashInvocation: "brew install jq", timestamp: t0 - 5),
            nearbyProjects: [], coInstalledWithin1h: [], overallConfidence: .high, collectedAt: t0
        )
        #expect(stored.agentAttribution?.agent == .codex)
    }

    // MARK: - Upgrading

    /// The JSON an older version stored for one package.
    private func storedPayload(id: String, command: String, commandAt: Double, prompt: String) -> String {
        """
        {"packageId":"\(id)","fsInstallTime":1700000000,"fsInstallTimeSource":null,"installCommand":null,
         "claudeCodeContext":{"sessionId":"s1","projectPath":"~/app","sessionSummary":null,
           "firstUserMessage":"\(prompt)","bashInvocation":"\(command)","timestamp":\(commandAt)},
         "nearbyProjects":[],"coInstalledWithin1h":[],"overallConfidence":"high","collectedAt":1700000000}
        """
    }

    @Test("every older database is cleaned up and keeps notes, snapshots and credit", arguments: [
        "v1_initial", "v2_package_artifact_paths", "v3_package_user_state",
        "v4_package_summary", "v5_provenance_file_cache", "v6_redact_stored_history",
    ])
    func upgradeFrom(version: String) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let order = ["v1_initial", "v2_package_artifact_paths", "v3_package_user_state",
                     "v4_package_summary", "v5_provenance_file_cache", "v6_redact_stored_history"]
        let reached = try #require(order.firstIndex(of: version))
        do {
            // As older versions opened it: deleted text stays in the file.
            var configuration = Configuration()
            configuration.prepareDatabase { try $0.execute(sql: "PRAGMA secure_delete = OFF") }
            let pool = try DatabasePool(path: folder.appendingPathComponent("installory.db").path, configuration: configuration)
            try Migrations.makeMigrator().migrate(pool, upTo: version)
            try pool.write { db in
                for (id, name, command, at) in [
                    ("brew::jq", "jq", "vault login \(marker) && brew install jq", 1_699_999_990.0),
                    ("brew::fd", "fd", "vault login \(marker) && brew install fd", 1_700_000_900.0),
                    ("brew::bat", "bat", "cat > a.sh <<EOF\\nbrew install bat\\nEOF", 1_699_999_990.0),
                    ("brew::eza", "eza", "echo \(marker) 'cut off …", 1_699_999_990.0),
                ] {
                    try db.execute(sql: """
                        INSERT INTO packages (id, manager, name, version, installed_at_confidence, last_seen)
                        VALUES (?, 'brew', ?, '1', 'high', 1700000000)
                        """, arguments: [id, name])
                    try db.execute(
                        sql: "INSERT INTO provenance_evidence VALUES (?, ?, 1700000000, 'high')",
                        arguments: [id, storedPayload(id: id, command: command, commandAt: at, prompt: "my prompt \(marker)")]
                    )
                }
                try db.execute(sql: "INSERT INTO snapshots VALUES ('snap', 1700000000, 'manual', 'my note', '{\"a\":1}')")
                if reached >= 2 {
                    try db.execute(sql: "INSERT INTO package_user_state VALUES ('brew::jq', 1, 1, 'keep this note', 1700000000)")
                }
                if reached >= 4 {
                    try db.execute(sql: "INSERT INTO provenance_file_cache VALUES ('codex', '/x', 1, 1, ?)", arguments: [Data(marker.utf8)])
                }
            }
            try pool.close()
        }
        #expect(try fileText(in: folder).contains(marker))

        let database = try Database(directory: folder)
        try database.pool.read { db in
            let all = try ProvenanceEvidence.fetchAll(db)
            #expect(all.count == 4)
            let byId = Dictionary(uniqueKeysWithValues: all.map { ($0.packageId, $0) })
            #expect(byId["brew::jq"]?.claudeCodeContext?.bashInvocation == "brew install jq")
            #expect(byId["brew::jq"]?.overallConfidence == .high)
            // Ran after the package was there; text inside a heredoc.
            #expect(byId["brew::fd"]?.claudeCodeContext == nil)
            #expect(byId["brew::fd"]?.overallConfidence == .low)
            #expect(byId["brew::bat"]?.claudeCodeContext == nil)
            // Cut short by an older version: the fact stays, the text goes.
            #expect(byId["brew::eza"]?.claudeCodeContext?.bashInvocation == "brew install eza …")
            #expect(try String.fetchOne(db, sql: "SELECT note FROM snapshots") == "my note")
            #expect(try String.fetchOne(db, sql: "SELECT payload FROM snapshots") == "{\"a\":1}")
            if reached >= 2 {
                let state = try #require(try Row.fetchOne(db, sql: "SELECT * FROM package_user_state"))
                #expect(state["note"] == "keep this note")
                #expect(state["is_pinned"] == 1)
                #expect(state["is_hidden"] == 1)
            }
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM provenance_file_cache") == 0)
            #expect(try Int.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil)
        }
        #expect(try !fileText(in: folder).contains(marker))
        // Opening it again changes nothing.
        #expect(try Database(directory: folder).pool.read { try ProvenanceEvidence.fetchCount($0) } == 4)
    }

    // MARK: - Erasing

    @Test("Clear History leaves nothing readable in the database files")
    func clearHistoryErasesFiles() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try Database(directory: folder)
        let dao = ProvenanceDAO(database: database)
        #expect(try await !dao.hasStoredHistory())
        try await database.pool.write { db in
            #expect(try Int.fetchOne(db, sql: "PRAGMA secure_delete") == 1)
            try db.execute(sql: "INSERT INTO packages (id, manager, name, version, installed_at_confidence, last_seen) VALUES ('brew::jq', 'brew', 'jq', '1', 'high', 1)")
        }
        try await dao.upsert(ProvenanceEvidence(
            packageId: "brew::jq", fsInstallTime: t0, fsInstallTimeSource: nil,
            installCommand: .init(timestamp: t0, command: "brew install \(marker)", shell: .zsh, cwd: nil),
            claudeCodeContext: nil, nearbyProjects: [], coInstalledWithin1h: [],
            overallConfidence: .high, collectedAt: t0
        ))
        #expect(try await dao.hasStoredHistory())
        #expect(try fileText(in: folder).contains(marker))
        try await dao.deleteAll()
        #expect(try await !dao.hasStoredHistory())
        #expect(try !fileText(in: folder).contains(marker))
    }

    // MARK: - Damaged file

    @Test("a damaged database is moved aside, not deleted, and a new one starts")
    func damagedDatabase() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = String(repeating: "this is not a database ", count: 400)
        let file = folder.appendingPathComponent("installory.db")
        try Data(text.utf8).write(to: file)
        #expect(throws: (any Error).self) { try Database(directory: folder) }

        let opened = try Database.openReplacingDamaged(directory: folder)
        let copy = try #require(opened.damagedCopy)
        #expect(copy.lastPathComponent.hasPrefix("installory-damaged-"))
        #expect(try String(contentsOf: copy, encoding: .utf8) == text)
        #expect(try opened.database.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM packages") } == 0)
        #expect(try Database.openReplacingDamaged(directory: folder).damagedCopy == nil)
    }

    @Test("notes and snapshots that can still be read come along to the new database")
    func damagedDatabaseKeepsNotes() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("installory.db")
        let snapshot = Snapshot(id: UUID(), createdAt: t0, reason: .manual, note: "before the upgrade",
                                payload: SnapshotPayload(managers: [.brew: [SnapshotPackage(name: "jq", version: "1.7", qualifier: nil, isExplicit: true)]]))
        let historyPage: Int
        do {
            let database = try Database(directory: folder)
            try database.pool.write { db in
                try PackageUserState(packageId: "brew::jq", isHidden: true, isPinned: true, note: "keep this", updatedAt: t0).insert(db)
                // A value of the wrong kind must be skipped, not crash the app.
                try db.execute(sql: "INSERT INTO package_user_state VALUES ('brew::bad', x'ff', 0, 'x', 1)")
                try snapshot.insert(db)
                // As if written by 1.6.1, so opening has to read the history table.
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier LIKE 'v7%'")
            }
            historyPage = try #require(try database.pool.read {
                try Int.fetchOne($0, sql: "SELECT rootpage FROM sqlite_master WHERE name = 'provenance_evidence'")
            })
            try database.emptyJournal()
            try database.pool.close()
        }
        var bytes = try Data(contentsOf: file)
        let pageSize = 4096
        bytes.replaceSubrange((historyPage - 1) * pageSize..<historyPage * pageSize, with: Data(repeating: 0xFF, count: pageSize))
        try bytes.write(to: file)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }

        let opened = try Database.openReplacingDamaged(directory: folder)
        let copy = try #require(opened.damagedCopy)
        let kept = try Data(contentsOf: copy)
        #expect(kept.count >= bytes.count)
        #expect(kept[(historyPage - 1) * pageSize..<historyPage * pageSize].allSatisfy { $0 == 0xFF })
        try opened.database.pool.read { db in
            let states = try PackageUserState.fetchAll(db)
            #expect(states.map(\.packageId) == ["brew::jq"])
            #expect(states.first?.note == "keep this")
            #expect(states.first?.isPinned == true)
            let restored = try Snapshot.fetchAll(db)
            #expect(restored.map(\.id) == [snapshot.id])
            #expect(restored.first?.note == "before the upgrade")
            #expect(restored.first?.payload.managers[.brew]?.first?.name == "jq")
        }
    }

    @Test("one unreadable history row doesn't hide all the others after an upgrade")
    func unreadableHistoryRowIsDropped() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let pool = try DatabasePool(path: folder.appendingPathComponent("installory.db").path)
            try Migrations.makeMigrator().migrate(pool, upTo: "v6_redact_stored_history")
            try await pool.write { [self] db in
                for id in ["brew::jq", "brew::fd", "brew::eza"] {
                    try db.execute(sql: """
                        INSERT INTO packages (id, manager, name, version, installed_at_confidence, last_seen)
                        VALUES (?, 'brew', ?, '1', 'high', 1700000000)
                        """, arguments: [id, String(id.dropFirst(6))])
                }
                try db.execute(sql: "INSERT INTO provenance_evidence VALUES ('brew::jq', '{\"packageId\":', 1, 'high')")
                // The row and its payload name different packages.
                try db.execute(sql: "INSERT INTO provenance_evidence VALUES ('brew::eza', ?, 1, 'high')",
                               arguments: [storedPayload(id: "brew::gone", command: "brew install eza", commandAt: 1_699_999_990, prompt: "")])
                try db.execute(sql: "INSERT INTO provenance_evidence VALUES ('brew::fd', ?, 1, 'high')",
                               arguments: [storedPayload(id: "brew::fd", command: "brew install fd", commandAt: 1_699_999_990, prompt: "")])
            }
            try pool.close()
        }
        let all = try await ProvenanceDAO(database: Database(directory: folder)).fetchAll()
        #expect(all.contains { $0.packageId == "brew::fd" && $0.claudeCodeContext != nil })
        #expect(!all.contains { $0.packageId == "brew::jq" })
    }

    @Test("history cleared while something was reading is gone from the files after the next start")
    func clearedWhileReading() async throws {
        let folder = try temporaryFolder()
        let crashed = try temporaryFolder()
        defer { for url in [folder, crashed] { try? FileManager.default.removeItem(at: url) } }
        let database = try Database(directory: folder)
        try await database.pool.write { [marker] db in
            try db.execute(sql: "INSERT INTO provenance_file_cache VALUES ('codex', '/x', 1, 1, ?)", arguments: [Data(marker.utf8)])
        }
        let snapshot = try database.pool.makeSnapshot()
        try await ProvenanceDAO(database: database).deleteAll()
        #expect(try fileText(in: folder).contains(marker))
        // The app is killed: the files stay as they are.
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where !file.lastPathComponent.hasSuffix("-shm") {
            try FileManager.default.copyItem(at: file, to: crashed.appendingPathComponent(file.lastPathComponent))
        }
        withExtendedLifetime(snapshot) {}
        let reopened = try Database(directory: crashed)
        #expect(try !fileText(in: crashed).contains(marker))
        withExtendedLifetime(reopened) {}
    }
}
