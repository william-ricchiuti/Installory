import Foundation
import GRDB

/// The Installory writable SQLite database.
///
/// Wraps a GRDB `DatabasePool` and runs migrations on initialization.
/// Consumers interact with the database through `pool` directly using
/// GRDB's read/write APIs.
///
/// The caller supplies an existing directory. The app uses its sandboxed
/// Application Support directory; external scan grants are unrelated to the
/// writable local cache.
public final class Database: Sendable {

    /// The underlying connection pool. Use for all reads and writes.
    public let pool: DatabasePool

    /// Opens (or creates) `installory.db` inside `directory` and applies migrations.
    ///
    /// - Parameter directory: The directory that will contain `installory.db`.
    ///   The directory must already exist; this initializer does not create it.
    /// - Throws: A GRDB `DatabaseError` if the pool cannot be opened, or a
    ///   migration error if the schema cannot be applied.
    public init(directory: URL) throws {
        let dbURL = directory.appendingPathComponent("installory.db")
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            // Overwrite deleted rows instead of only unlinking them, so cleared
            // history can't be read back from the file.
            try db.execute(sql: "PRAGMA secure_delete = ON")
        }
        pool = try DatabasePool(path: dbURL.path, configuration: configuration)
        try Migrations.run(pool)
        // Not being able to tidy up is no reason to refuse to open; it is
        // tried again on the next launch.
        try? wipeLeftoversOnce()
        // Clearing history can't empty the journal while something is reading,
        // and the app may quit without closing the database.
        try? emptyJournal()
    }

    /// Databases written before `secure_delete` was on still hold erased text
    /// in their free space. Rebuilds the file once; `user_version` records that
    /// it was done.
    private func wipeLeftoversOnce() throws {
        let level = try pool.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? 0 }
        guard level < Self.wipedLevel else { return }
        try pool.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM")
            try db.checkpoint(.truncate)
            try db.execute(sql: "PRAGMA user_version = \(Self.wipedLevel)")
        }
    }

    private static let wipedLevel = 1

    /// Moves pending changes from the write-ahead log into the main file and
    /// empties the log.
    func emptyJournal() throws {
        _ = try pool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
    }

    /// Opens the database like ``init(directory:)``. When the file is damaged
    /// it is moved aside (never deleted) and a new one is started, with the
    /// notes and snapshots that can still be read. The rest of the file can be
    /// scanned again; those can't.
    ///
    /// - Returns: The database, and where the damaged file went, if it was damaged.
    public static func openReplacingDamaged(
        directory: URL,
        now: Date = Date()
    ) throws -> (database: Database, damagedCopy: URL?) {
        do {
            return (try Database(directory: directory), nil)
        } catch let error as DatabaseError
            where [.SQLITE_NOTADB, .SQLITE_CORRUPT].contains(error.resultCode) {
            let stamp = ISO8601DateFormatter()
            stamp.formatOptions = [.withFullDate, .withTime]
            let base = "installory-damaged-\(stamp.string(from: now))"
            var copy = directory.appendingPathComponent("\(base).db")
            var attempt = 2
            while FileManager.default.fileExists(atPath: copy.path) {
                copy = directory.appendingPathComponent("\(base)-\(attempt).db")
                attempt += 1
            }
            let original = directory.appendingPathComponent("installory.db")
            // The side files belong to the damaged database; a new one must
            // never pick them up.
            for suffix in ["-wal", "-shm"] {
                let side = URL(fileURLWithPath: original.path + suffix)
                guard FileManager.default.fileExists(atPath: side.path) else { continue }
                try FileManager.default.moveItem(at: side, to: URL(fileURLWithPath: copy.path + suffix))
            }
            try FileManager.default.moveItem(at: original, to: copy)
            let database = try Database(directory: directory)
            // The new file works without them, so a failure here is no reason
            // to refuse to open.
            try? database.recoverUserData(from: copy)
            return (database, copy)
        }
    }

    /// Copies what a person made themselves out of a damaged database.
    private func recoverUserData(from damaged: URL) throws {
        var configuration = Configuration()
        configuration.readonly = true
        let source = try DatabaseQueue(path: damaged.path, configuration: configuration)
        let states: [PackageUserState] = Self.readableRows(
            of: "package_user_state",
            text: ["package_id"], numbers: ["is_hidden", "is_pinned", "updated_at"], in: source
        )
        let snapshots: [Snapshot] = Self.readableRows(
            of: "snapshots",
            text: ["id", "reason", "payload"], numbers: ["created_at"], in: source
        )
        try? source.close()
        try pool.write { db in
            for state in states { try state.insert(db, onConflict: .ignore) }
            for snapshot in snapshots {
                // The clean-up of older databases has already run on the new one.
                try Snapshot(
                    id: snapshot.id,
                    createdAt: snapshot.createdAt,
                    reason: snapshot.reason,
                    note: snapshot.note,
                    payload: snapshot.payload.mappingQualifiers(ExportText.withoutCredentials)
                ).insert(db, onConflict: .ignore)
            }
        }
    }

    /// Reads from both ends of the table, because reading stops at a damaged page.
    /// Rows whose columns don't hold the expected kind of value are left out:
    /// decoding them would stop the app.
    private static func readableRows<Record: FetchableRecord>(
        of table: String,
        text: [String],
        numbers: [String],
        in source: DatabaseQueue
    ) -> [Record] {
        let isSound = (text.map { "typeof(\($0)) = 'text'" }
            + numbers.map { "typeof(\($0)) IN ('integer', 'real')" }
            + ["typeof(note) IN ('text', 'null')"]).joined(separator: " AND ")
        var found: [Int64: Record] = [:]
        for order in ["ASC", "DESC"] {
            let finished: Void? = try? source.read { db in
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT rowid AS source_rowid, * FROM \(table) WHERE \(isSound) ORDER BY rowid \(order)
                    """)
                while let row = try rows.next() {
                    let rowID: Int64 = row["source_rowid"]
                    if let record = try? Record(row: row) { found[rowID] = record }
                }
            }
            if finished != nil { break }
        }
        return found.sorted { $0.key < $1.key }.map(\.value)
    }
}
