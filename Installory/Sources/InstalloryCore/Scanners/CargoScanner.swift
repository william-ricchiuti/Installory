import Foundation

/// Scans binaries installed by `cargo install` by reading Cargo's
/// `$CARGO_HOME/.crates2.json` metadata file (falling back to `~/.cargo`), or
/// the older `.crates.toml` when that is the only one.
///
/// No `cargo` invocation is made.
public struct CargoScanner: PackageScanner, Sendable {
    public let manager: PackageManager = .cargo

    private let directoryAccess: any DirectoryAccessProvider
    private let homeDirectory: URL
    private let environment: PackageManagerEnvironment

    public init(
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        homeDirectory: URL = UserHome.directory,
        environment: PackageManagerEnvironment = .current
    ) {
        self.directoryAccess = directoryAccess
        self.homeDirectory = homeDirectory
        self.environment = environment
    }

    public func isAvailable() async -> Bool {
        guard !Task.isCancelled else { return false }
        let isAvailable = directoryAccess.fileExists(at: cratesFile)
            || directoryAccess.fileExists(at: legacyCratesFile)
        return !Task.isCancelled && isAvailable
    }

    public var unavailableReason: String {
        "Cargo install metadata not granted or not found"
    }

    public func scan() async throws -> [Package] {
        try Task.checkCancellation()
        let metadata = directoryAccess.fileExists(at: cratesFile)
            ? try JSONDecoder().decode(CargoCratesMetadata.self, from: try readRecord(cratesFile))
            : Self.parseLegacyRecord(String(decoding: try readRecord(legacyCratesFile), as: UTF8.self))
        try Task.checkCancellation()
        var sizer = BoundedDirectorySizer(directoryAccess: directoryAccess)
        var packages: [Package] = []

        // Dictionary order is unspecified. A stable key order makes both package
        // output and consumption of the scan-wide size budget deterministic.
        // A crate from crates.io comes before one of the same name from Git or a
        // local folder, and is the one that keeps the short id.
        let keys = metadata.installs.keys.sorted {
            let first = $0.contains(" (registry+"), second = $1.contains(" (registry+")
            return first == second ? $0 < $1 : first
        }
        var usedIDs: Set<String> = []
        for key in keys {
            try Task.checkCancellation()
            guard let install = metadata.installs[key],
                  let package = try await makePackage(
                    key: key, install: install, usedIDs: &usedIDs, sizer: &sizer
                  )
            else { continue }
            packages.append(package)
        }

        let sortedPackages = packages.sorted { $0.name < $1.name }
        try Task.checkCancellation()
        return sortedPackages
    }

    private var cargoHome: URL {
        environment.cargoHome(
            fallback: homeDirectory.appendingPathComponent(".cargo")
        )
    }

    private var legacyCratesFile: URL {
        cargoHome.appendingPathComponent(".crates.toml")
    }

    private static let maximumRecordBytes = 16 * 1_024 * 1_024

    /// Reads Cargo's record, refusing anything that isn't a plain file so the
    /// scan can't get stuck waiting on it.
    private func readRecord(_ url: URL) throws -> Data {
        let target = directoryAccess.resolvingSymlinks(at: url)
        if let kind = try? directoryAccess.metadata(at: target).kind, kind != .regularFile {
            throw CocoaError(.fileReadUnknown)
        }
        let data = try directoryAccess.data(
            contentsOf: target, maximumBytes: Self.maximumRecordBytes, from: .prefix
        )
        try Task.checkCancellation()
        return data
    }

    /// Reads `.crates.toml`, whose `[v1]` table has one line per crate:
    /// `"ripgrep 14.1.0 (registry+https://...)" = ["rg"]`. Cargo writes a long
    /// list of programs over several lines.
    private static func parseLegacyRecord(_ text: String) -> CargoCratesMetadata {
        var installs: [String: CargoInstall] = [:]
        var key: String?
        var programs = ""
        func finish() {
            guard let finishedKey = key else { return }
            let names = programs.split(separator: "\"", omittingEmptySubsequences: false)
                .enumerated().filter { !$0.offset.isMultiple(of: 2) }.map { String($0.element) }
            installs[finishedKey] = CargoInstall(bins: names)
            key = nil
            programs = ""
        }
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if key == nil {
                guard line.hasPrefix("\""), let separator = line.range(of: "\" = [") else { continue }
                key = String(line[line.index(after: line.startIndex)..<separator.lowerBound])
                programs = String(line[separator.upperBound...])
            } else {
                programs += line
            }
            if programs.hasSuffix("]") { finish() }
        }
        return CargoCratesMetadata(installs: installs)
    }

    private var cratesFile: URL {
        cargoHome.appendingPathComponent(".crates2.json")
    }

    private func makePackage(
        key: String,
        install: CargoInstall,
        usedIDs: inout Set<String>,
        sizer: inout BoundedDirectorySizer
    ) async throws -> Package? {
        try Task.checkCancellation()
        guard let parsed = parseInstallKey(key) else { return nil }
        let binPaths = try validatedBinPaths(install.bins)
        let binPath = binPaths?.first
        let sizeBytes: Int64?
        if let binPaths, !binPaths.isEmpty {
            sizeBytes = (try await sizer.measure(
                binPaths
                    .sorted { $0.path < $1.path }
                    .map(SizeRoot.file),
                constrainedTo: cargoHome
            )).sizeBytes
        } else {
            sizeBytes = nil
        }
        try Task.checkCancellation()

        // Notes and history are stored under the short id. A second crate of the
        // same name, from another source, gets its source added.
        var id = "cargo::\(parsed.name)"
        if !usedIDs.insert(id).inserted {
            id += "::\(parsed.source ?? parsed.version)"
            guard usedIDs.insert(id).inserted else { return nil }
        }

        return Package(
            id: id,
            manager: .cargo,
            // Cargo records the source in the install key. Reusing the existing
            // qualifier field carries it through persistence and snapshots without
            // a schema change so restore scripts can reproduce the source.
            qualifier: parsed.source,
            name: parsed.name,
            version: parsed.version,
            installPath: binPath ?? cargoHome,
            installedAt: binPath.flatMap { directoryAccess.modificationDate(at: $0) }
                ?? directoryAccess.modificationDate(at: cratesFile),
            installedAtConfidence: .medium,
            sizeBytes: sizeBytes,
            isExplicit: true,
            isReadOnly: false,
            dependencies: [],
            lastSeen: Date()
        )
    }

    /// Returns every declared binary below `<cargo-home>/bin`, or nil when any
    /// declaration is not a basename. Validation completes before filesystem
    /// access so one hostile entry cannot escape the owned Cargo directory.
    private func validatedBinPaths(_ bins: [String]?) throws -> [URL]? {
        guard let bins else { return [] }
        let binDirectory = cargoHome.appendingPathComponent("bin")
        var paths: [URL] = []
        paths.reserveCapacity(bins.count)

        for bin in bins {
            try Task.checkCancellation()
            guard isSafeBinBasename(bin) else { return nil }
            paths.append(binDirectory.appendingPathComponent(bin))
        }
        return paths
    }

    private func isSafeBinBasename(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.unicodeScalars.contains(where: { $0.value == 0 })
            && NSString(string: name).lastPathComponent == name
    }

    /// Drops a user name, password or token from the source's address, as in
    /// `git+https://user:token@github.com/corp/tool`. The source is saved,
    /// exported and written into restore scripts. SSH addresses keep their user
    /// name, which is part of the address and not a secret.
    private static func removingSignIn(from source: String) -> String {
        guard let scheme = source.range(of: "://") else { return source }
        let rest = source[scheme.upperBound...]
        let hostEnd = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
        guard let at = rest[..<hostEnd].lastIndex(of: "@") else { return source }
        let signIn = rest[..<at]
        let kept: String
        if source[..<scheme.lowerBound].lowercased().hasSuffix("ssh") {
            kept = signIn.split(separator: ":", maxSplits: 1).first.map { "\($0)@" } ?? ""
        } else {
            kept = ""
        }
        return String(source[..<scheme.upperBound]) + kept + String(rest[rest.index(after: at)...])
    }

    /// Cargo install keys look like:
    /// `ripgrep 14.1.0 (registry+https://github.com/rust-lang/crates.io-index)`.
    private func parseInstallKey(
        _ key: String
    ) -> (name: String, version: String, source: String?)? {
        let packageAndVersion: String
        let source: String?
        // The first bracket opens the source. A local folder's path can contain
        // more of them.
        if key.hasSuffix(")"),
           let sourceRange = key.range(of: " (") {
            packageAndVersion = String(key[..<sourceRange.lowerBound])
            let sourceStart = sourceRange.upperBound
            let sourceEnd = key.index(before: key.endIndex)
            let parsedSource = String(key[sourceStart..<sourceEnd])
            guard !parsedSource.isEmpty else { return nil }
            source = Self.removingSignIn(from: parsedSource)
        } else if key.contains(" (") {
            return nil
        } else {
            packageAndVersion = key
            source = nil
        }

        let parts = packageAndVersion.split(separator: " ")
        guard parts.count >= 2, let version = parts.last else { return nil }
        let name = parts.dropLast().joined(separator: " ")
        guard !name.isEmpty else { return nil }
        return (name, String(version), source)
    }
}

private struct CargoCratesMetadata: Decodable, Sendable {
    let installs: [String: CargoInstall]
}

private struct CargoInstall: Decodable, Sendable {
    let bins: [String]?
}
