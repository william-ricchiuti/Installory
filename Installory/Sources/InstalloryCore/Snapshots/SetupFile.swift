import Foundation

/// Why a file chosen as a saved setup can't be used. The descriptions are
/// written to be shown to the user as they are.
public enum SetupFileError: Error, LocalizedError, Equatable, Sendable {
    /// The file isn't JSON.
    case notJSON
    /// Valid JSON, but not something Installory wrote.
    case notASetup
    /// A setup file without a single package.
    case empty
    /// Written by a later version whose layout this one doesn't know.
    case newerVersion
    /// Far larger than any setup file.
    case tooLarge

    public var errorDescription: String? {
        switch self {
        case .notJSON:
            "This file isn\u{2019}t readable as JSON."
        case .notASetup:
            "This file isn\u{2019}t a saved setup. Choose a setup file or a JSON inventory that Installory saved."
        case .empty:
            "This saved setup doesn\u{2019}t list any packages."
        case .newerVersion:
            "This saved setup was made by a newer version of Installory. Update Installory on this Mac, then try again."
        case .tooLarge:
            "This file is too large to be a saved setup."
        }
    }
}

extension Baseline {
    /// Suggested name for the save panel.
    public static let suggestedFileName = "installory-setup.json"

    /// Largest file the importer reads. A setup of 10,000 packages is about 1 MB.
    static let maximumFileSize = 32 * 1024 * 1024

    private static let fileFormat = "installory-setup"
    private static let fileVersion = 1

    // MARK: - Saving

    /// Contents of a setup file for `packages`, ready to write to disk and to
    /// open on another Mac with ``load(contentsOf:homeDirectory:)``.
    ///
    /// Locations inside the home folder are written as `~`, so the file doesn't
    /// carry the account name, and sign-in details are removed from addresses.
    public static func fileContents(
        for packages: [Package],
        savedAt: Date = Date(),
        homeDirectory: URL = UserHome.directory
    ) throws -> Data {
        let home = HomePathRedactor(homeDirectory: homeDirectory)
        let ordered = packages.sorted { $0.id < $1.id }
        let file = SetupFile(
            format: fileFormat,
            version: fileVersion,
            savedAt: savedAt,
            managers: SnapshotPayload(packages: ordered).mappingQualifiers { home.display(path: $0) }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(file)
    }

    // MARK: - Opening

    /// Reads a setup file the user chose.
    public static func load(
        contentsOf url: URL,
        homeDirectory: URL = UserHome.directory
    ) throws -> SnapshotPayload {
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maximumFileSize {
            throw SetupFileError.tooLarge
        }
        return try decode(Data(contentsOf: url), homeDirectory: homeDirectory)
    }

    /// Reads any setup format Installory has written:
    /// - a setup file from ``fileContents(for:savedAt:homeDirectory:)``;
    /// - the array from the "Export Inventory as JSON" command;
    /// - a bare ``SnapshotPayload``, or a whole ``Snapshot`` around one.
    ///
    /// Package managers this version doesn't know are skipped.
    public static func decode(
        _ data: Data,
        homeDirectory: URL = UserHome.directory
    ) throws -> SnapshotPayload {
        guard data.count <= maximumFileSize else { throw SetupFileError.tooLarge }
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw SetupFileError.notJSON
        }

        let payload: SnapshotPayload
        do {
            if let items = root as? [Any] {
                guard !items.isEmpty else { throw SetupFileError.empty }
                payload = try inventoryPayload(from: data)
            } else if let object = root as? [String: Any] {
                payload = try objectPayload(object, data: data)
            } else {
                throw SetupFileError.notASetup
            }
        } catch is DecodingError {
            throw SetupFileError.notASetup
        }

        guard payload.managers.values.contains(where: { !$0.isEmpty }) else {
            throw SetupFileError.empty
        }
        let homePath = HomePathRedactor(homeDirectory: homeDirectory).homePath
        return payload.mappingQualifiers { path in
            path == "~" || path.hasPrefix("~/") ? homePath + path.dropFirst() : path
        }
    }

    private static func objectPayload(_ object: [String: Any], data: Data) throws -> SnapshotPayload {
        if object["format"] as? String == fileFormat {
            guard let version = object["version"] as? Int else { throw SetupFileError.notASetup }
            guard version <= fileVersion else { throw SetupFileError.newerVersion }
            return try JSONDecoder().decode(ManagersEnvelope.self, from: data).managers
        }
        if object["payload"] is [String: Any] {
            let payload = try JSONDecoder().decode(PayloadEnvelope.self, from: data).payload
            guard !payload.managers.isEmpty else { throw SetupFileError.notASetup }
            return payload
        }
        // Unknown keys are skipped when decoding, so without this check any
        // JSON object would pass as a setup with nothing in it.
        guard object.keys.contains(where: { PackageManager(rawValue: $0) != nil }) else {
            throw object.isEmpty ? SetupFileError.empty : SetupFileError.notASetup
        }
        return try JSONDecoder().decode(SnapshotPayload.self, from: data)
    }

    private static func inventoryPayload(from data: Data) throws -> SnapshotPayload {
        let entries = try JSONDecoder().decode([InventoryEntry].self, from: data)
        var managers: [PackageManager: [SnapshotPackage]] = [:]
        for entry in entries {
            guard let manager = PackageManager(rawValue: entry.manager) else { continue }
            managers[manager, default: []].append(
                SnapshotPackage(
                    name: entry.name,
                    version: entry.version,
                    qualifier: entry.qualifier,
                    isExplicit: entry.isExplicit ?? true
                )
            )
        }
        guard !managers.isEmpty else { throw SetupFileError.notASetup }
        return SnapshotPayload(managers: managers)
    }

    // MARK: - File layouts

    private struct SetupFile: Encodable {
        let format: String
        let version: Int
        let savedAt: Date
        let managers: SnapshotPayload
    }

    private struct ManagersEnvelope: Decodable {
        let managers: SnapshotPayload
    }

    private struct PayloadEnvelope: Decodable {
        let payload: SnapshotPayload
    }

    /// The part of an exported ``Package`` a comparison needs. Reading only
    /// this keeps exports from other versions of the app importable.
    private struct InventoryEntry: Decodable {
        let manager: String
        let name: String
        let version: String
        let qualifier: String?
        let isExplicit: Bool?
    }
}

extension SnapshotPayload {
    /// Groups `packages` by manager, without sign-in details in addresses.
    init(packages: [Package]) {
        var grouped: [PackageManager: [SnapshotPackage]] = [:]
        for package in packages {
            grouped[package.manager, default: []].append(
                SnapshotPackage(
                    name: package.name,
                    version: package.version,
                    qualifier: package.qualifier.map(ExportText.withoutCredentials),
                    isExplicit: package.isExplicit
                )
            )
        }
        self.init(managers: grouped)
    }

    func mappingQualifiers(_ transform: (String) -> String) -> SnapshotPayload {
        SnapshotPayload(managers: managers.mapValues { packages in
            packages.map {
                SnapshotPackage(
                    name: $0.name,
                    version: $0.version,
                    qualifier: $0.qualifier.map(transform),
                    isExplicit: $0.isExplicit
                )
            }
        })
    }
}
