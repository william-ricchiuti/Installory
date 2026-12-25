import Foundation
import GRDB

/// Append-only migration definitions for the Installory SQLite database.
///
/// **Never modify a registered migration after it has been shipped.**
/// Add a new `registerMigration` call for every schema change.
/// `DatabaseMigrator` guarantees each migration runs exactly once.
public enum Migrations {

    /// Applies all pending migrations to `writer`.
    ///
    /// Safe to call multiple times — already-applied migrations are skipped.
    public static func run(_ writer: some DatabaseWriter) throws {
        try makeMigrator().migrate(writer)
    }

    /// Builds the complete ordered migration chain.
    ///
    /// Kept internal so upgrade-path tests can migrate a database to an exact
    /// previously shipped boundary before applying the remaining migrations.
    /// Production callers should use ``run(_:)``.
    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_initial", migrate: v1Initial)
        migrator.registerMigration("v2_package_artifact_paths", migrate: v2PackageArtifactPaths)
        migrator.registerMigration("v3_package_user_state", migrate: v3PackageUserState)
        migrator.registerMigration("v4_package_summary", migrate: v4PackageSummary)
        migrator.registerMigration("v5_provenance_file_cache", migrate: v5ProvenanceFileCache)
        migrator.registerMigration("v6_redact_stored_history", migrate: v6RedactStoredHistory)
        migrator.registerMigration("v7_keep_only_install_commands", migrate: v7KeepOnlyInstallCommands)
        return migrator
    }

    // MARK: - Migration bodies

    private static func v1Initial(_ db: GRDB.Database) throws {
        // packages — current inventory
        try db.execute(sql: """
            CREATE TABLE packages (
                id                      TEXT PRIMARY KEY,
                manager                 TEXT NOT NULL,
                qualifier               TEXT,
                name                    TEXT NOT NULL,
                version                 TEXT NOT NULL,
                install_path            TEXT,
                installed_at            REAL,
                installed_at_confidence TEXT NOT NULL,
                size_bytes              INTEGER,
                is_explicit             INTEGER NOT NULL DEFAULT 0,
                is_read_only            INTEGER NOT NULL DEFAULT 0,
                dependencies            TEXT NOT NULL DEFAULT '[]',
                last_seen               REAL NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX idx_packages_manager ON packages(manager)")
        try db.execute(sql: "CREATE INDEX idx_packages_name ON packages(name)")

        // provenance_evidence — structured signals, stored as JSON payload
        // collected_at and overall_confidence are extracted as columns
        // so queries can filter by confidence without deserializing the blob.
        try db.execute(sql: """
            CREATE TABLE provenance_evidence (
                package_id         TEXT PRIMARY KEY,
                payload            TEXT NOT NULL,
                collected_at       REAL NOT NULL,
                overall_confidence TEXT NOT NULL,
                FOREIGN KEY (package_id) REFERENCES packages(id) ON DELETE CASCADE
            )
            """)

        // snapshots — point-in-time export manifests
        try db.execute(sql: """
            CREATE TABLE snapshots (
                id         TEXT PRIMARY KEY,
                created_at REAL NOT NULL,
                reason     TEXT NOT NULL,
                note       TEXT,
                payload    TEXT NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX idx_snapshots_created ON snapshots(created_at DESC)")

        // scan_runs — diagnostic log of scanner invocations
        try db.execute(sql: """
            CREATE TABLE scan_runs (
                id                  TEXT PRIMARY KEY,
                started_at          REAL NOT NULL,
                completed_at        REAL,
                per_manager_results TEXT NOT NULL
            )
            """)
    }

    private static func v2PackageArtifactPaths(_ db: GRDB.Database) throws {
        try db.execute(sql: "ALTER TABLE packages ADD COLUMN artifact_paths TEXT")
    }

    /// Per-package user annotations: hide/pin flags and a free-form note.
    ///
    /// No foreign key is declared on purpose: user state must survive a
    /// package disappearing from the inventory (the rows it references are
    /// reconciled, not preserved), and the note/pin flags have no meaning for
    /// a package the user has never seen. Orphaned rows are harmless and
    /// cleaned up opportunistically when a package row is recreated.
    private static func v3PackageUserState(_ db: GRDB.Database) throws {
        try db.execute(sql: """
            CREATE TABLE package_user_state (
                package_id TEXT PRIMARY KEY,
                is_hidden  INTEGER NOT NULL DEFAULT 0,
                is_pinned  INTEGER NOT NULL DEFAULT 0,
                note       TEXT,
                updated_at REAL NOT NULL
            )
            """)
        try db.execute(sql: "CREATE INDEX idx_package_user_state_pinned ON package_user_state(is_pinned)")
    }

    /// Scanner-supplied one-line package summary (skill frontmatter or editor
    /// extension `package.json` description). Nullable so existing rows and
    /// managers without such metadata are unaffected.
    private static func v4PackageSummary(_ db: GRDB.Database) throws {
        try db.execute(sql: "ALTER TABLE packages ADD COLUMN summary TEXT")
    }

    /// Per-session-file cache of extracted install records so unchanged agent
    /// logs are not re-parsed every scan. `payload` holds JSON of records whose
    /// text was already redacted — never raw log lines. Keyed by collector
    /// source and file path; `size` + `modified_at` identify the file version.
    /// Cleared together with `provenance_evidence` by ProvenanceDAO.deleteAll.
    private static func v5ProvenanceFileCache(_ db: GRDB.Database) throws {
        try db.execute(sql: """
            CREATE TABLE provenance_file_cache (
                source      TEXT NOT NULL,
                path        TEXT NOT NULL,
                size        INTEGER NOT NULL,
                modified_at REAL NOT NULL,
                payload     BLOB NOT NULL,
                PRIMARY KEY (source, path)
            )
            """)
    }

    /// 1.6.1: Install History no longer keeps the user's first prompt, and its
    /// redaction rules now catch more credential shapes. Rewrites every stored
    /// evidence row through the current redactor (which drops the prompt) and
    /// clears the per-file cache, whose payloads were redacted by the older
    /// rules; the cache rebuilds on the next Install History run.
    private static func v6RedactStoredHistory(_ db: GRDB.Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT package_id, payload FROM provenance_evidence")
        for row in rows {
            let packageID: String = row["package_id"]
            if let evidence = try? ProvenanceEvidence(row: row) {
                // Decoding redacts; saving re-encodes only the redacted form.
                try evidence.update(db)
                continue
            }
            // A payload the current model can't decode: at least remove the
            // first prompt from the raw JSON.
            let payload: String = row["payload"]
            guard let data = payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let stripped = try? JSONSerialization.data(withJSONObject: removingFirstUserMessage(object)),
                  let text = String(data: stripped, encoding: .utf8) else { continue }
            try db.execute(
                sql: "UPDATE provenance_evidence SET payload = ? WHERE package_id = ?",
                arguments: [text, packageID]
            )
        }
        try db.execute(sql: "DELETE FROM provenance_file_cache")
    }

    /// 1.6.2: Install History keeps only the install command itself, not the
    /// whole command line around it, which could hold passwords. Also drops
    /// stored credits for commands that ran after the package was already there,
    /// and clears the per-file cache so logs are read again with today's rules.
    ///
    /// Saved snapshots keep everything except sign-ins inside addresses, which
    /// 1.6.1 stored for Cargo packages from private Git servers and registries.
    /// Touches no other table.
    private static func v7KeepOnlyInstallCommands(_ db: GRDB.Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT e.package_id, e.payload, p.name, p.manager
            FROM provenance_evidence e LEFT JOIN packages p ON p.id = e.package_id
            """)
        for row in rows {
            let packageID: String = row["package_id"]
            if let evidence = try? ProvenanceEvidence(row: row),
               let name = row["name"] as String?,
               let manager = (row["manager"] as String?).flatMap(PackageManager.init(rawValue:)) {
                let cleaned = evidence.cleanedForStorage(packageName: name, manager: manager)
                if cleaned.packageId == packageID {
                    try cleaned.update(db)
                    continue
                }
            }
            // One row that can't be decoded makes loading all of them fail, so
            // it is dropped; it is found again if the logs still show it.
            guard (try? ProvenanceEvidence(row: row)) != nil else {
                try db.execute(sql: "DELETE FROM provenance_evidence WHERE package_id = ?", arguments: [packageID])
                continue
            }
            // From a package manager this version doesn't know: blank its free text.
            let payload: String = row["payload"]
            let object = payload.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }
            let text = object
                .flatMap { try? JSONSerialization.data(withJSONObject: blankingCommands($0)) }
                .flatMap { String(data: $0, encoding: .utf8) }
            try db.execute(
                sql: "UPDATE provenance_evidence SET payload = ? WHERE package_id = ?",
                arguments: [text ?? "{}", packageID]
            )
        }
        try db.execute(sql: "DELETE FROM provenance_file_cache")
        try removeSignInsFromSnapshots(db)
    }

    /// Works on the raw JSON, so package managers and fields this version doesn't
    /// know are kept. Rows without a sign-in, and rows that aren't readable, stay
    /// exactly as they are.
    private static func removeSignInsFromSnapshots(_ db: GRDB.Database) throws {
        // One at a time: a payload can hold thousands of packages.
        let rowIDs = try Int64.fetchAll(db, sql: """
            SELECT rowid FROM snapshots WHERE typeof(payload) = 'text' AND instr(payload, '@') > 0
            """)
        for rowID in rowIDs {
            guard let payload = try String.fetchOne(
                      db, sql: "SELECT payload FROM snapshots WHERE rowid = ?", arguments: [rowID]
                  ),
                  let managers = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any]
            else { continue }
            var changed = false
            let cleaned = managers.mapValues { value -> Any in
                guard let packages = value as? [Any] else { return value }
                return packages.map { entry -> Any in
                    guard var package = entry as? [String: Any],
                          let address = package["qualifier"] as? String else { return entry }
                    let withoutSignIn = ExportText.withoutCredentials(address)
                    guard withoutSignIn != address else { return entry }
                    changed = true
                    package["qualifier"] = withoutSignIn
                    return package
                }
            }
            guard changed,
                  let data = try? JSONSerialization.data(withJSONObject: cleaned),
                  let text = String(data: data, encoding: .utf8) else { continue }
            try db.execute(sql: "UPDATE snapshots SET payload = ? WHERE rowid = ?", arguments: [text, rowID])
        }
    }

    private static func blankingCommands(_ value: Any) -> Any {
        if var dictionary = value as? [String: Any] {
            for (key, nested) in dictionary {
                let isCommand = ["bashInvocation", "command", "firstUserMessage"].contains(key) && nested is String
                dictionary[key] = isCommand ? "" : blankingCommands(nested)
            }
            return dictionary
        }
        if let array = value as? [Any] {
            return array.map(blankingCommands)
        }
        return value
    }

    private static func removingFirstUserMessage(_ value: Any) -> Any {
        if var dictionary = value as? [String: Any] {
            dictionary.removeValue(forKey: "firstUserMessage")
            for (key, nested) in dictionary {
                dictionary[key] = removingFirstUserMessage(nested)
            }
            return dictionary
        }
        if let array = value as? [Any] {
            return array.map(removingFirstUserMessage)
        }
        return value
    }
}
