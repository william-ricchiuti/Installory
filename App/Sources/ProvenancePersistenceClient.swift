import Foundation
import InstalloryCore

/// Small injectable boundary around sensitive provenance persistence.
///
/// Keeping these operations behind sendable closures lets app-logic tests prove
/// failure behavior without corrupting a real database, while production still
/// delegates to the GRDB-backed actor in InstalloryCore.
struct ProvenancePersistenceClient: Sendable {
    let fetchAll: @Sendable () async throws -> [ProvenanceEvidence]
    let upsertAll: @Sendable ([ProvenanceEvidence]) async throws -> Void
    let deleteAll: @Sendable () async throws -> Void
    /// True while anything is stored, including rows for packages that are gone.
    let hasStoredHistory: @Sendable () async throws -> Bool

    init(
        fetchAll: @escaping @Sendable () async throws -> [ProvenanceEvidence],
        upsertAll: @escaping @Sendable ([ProvenanceEvidence]) async throws -> Void,
        deleteAll: @escaping @Sendable () async throws -> Void,
        hasStoredHistory: (@Sendable () async throws -> Bool)? = nil
    ) {
        self.fetchAll = fetchAll
        self.upsertAll = upsertAll
        self.deleteAll = deleteAll
        self.hasStoredHistory = hasStoredHistory ?? { try await !fetchAll().isEmpty }
    }

    init(dao: ProvenanceDAO) {
        self.init(
            fetchAll: { try await dao.fetchAll() },
            upsertAll: { try await dao.upsertAll($0) },
            deleteAll: { try await dao.deleteAll() },
            hasStoredHistory: { try await dao.hasStoredHistory() }
        )
    }
}

/// The same kind of boundary for pins, notes and hidden packages.
struct PackageUserStatePersistenceClient: Sendable {
    let fetchAll: @Sendable () async throws -> [PackageUserState]
    let upsert: @Sendable (PackageUserState) async throws -> Void

    init(
        fetchAll: @escaping @Sendable () async throws -> [PackageUserState],
        upsert: @escaping @Sendable (PackageUserState) async throws -> Void
    ) {
        self.fetchAll = fetchAll
        self.upsert = upsert
    }

    init(dao: PackageUserStateDAO) {
        self.init(
            fetchAll: { try await dao.fetchAll() },
            upsert: { try await dao.upsert($0) }
        )
    }
}
