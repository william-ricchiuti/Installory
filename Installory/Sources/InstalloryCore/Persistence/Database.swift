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
    /// it is moved aside (never deleted) and a new, empty one is started.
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
            return (try Database(directory: directory), copy)
        }
    }
}
