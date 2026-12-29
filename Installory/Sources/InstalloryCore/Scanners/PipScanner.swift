import Foundation

/// Scans Python packages by walking `*.dist-info` directories, and the older
/// `*.egg-info` ones, inside each interpreter's `site-packages` directories.
///
/// No Python or `pip` invocation is made. All data comes from reading
/// `METADATA`, `RECORD`, `INSTALLER`, and `REQUESTED` files directly.
///
/// Each interpreter's packages are tagged with the interpreter's executable
/// path as `qualifier`, so `requests` installed under pyenv 3.11 and
/// `requests` installed under Homebrew 3.12 are two distinct `Package` rows.
public struct PipScanner: PackageScanner, Sendable {
    public let manager: PackageManager = .pip

    private let discovery: PythonInterpreterDiscovery
    private let denials = PermissionDenialRecorder()
    private let parser: DistInfoParser
    private let directoryAccess: any DirectoryAccessProvider

    public init(
        discovery: PythonInterpreterDiscovery = PythonInterpreterDiscovery(),
        parser: DistInfoParser = DistInfoParser(),
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider()
    ) {
        self.discovery = discovery
        self.parser = parser
        self.directoryAccess = directoryAccess
    }

    // MARK: - PackageScanner

    public func isAvailable() async -> Bool {
        guard !Task.isCancelled else { return false }
        let isAvailable = !discovery.discover().isEmpty
        return !Task.isCancelled && isAvailable
    }

    public func scan() async throws -> [Package] {
        try Task.checkCancellation()
        denials.reset()
        var seen: Set<String> = []
        var packages: [Package] = []
        var sizer = BoundedDirectorySizer(directoryAccess: directoryAccess)
        let interpreters = discovery.discover()
        try Task.checkCancellation()
        for interpreter in interpreters {
            try Task.checkCancellation()
            let found = try await packagesFor(interpreter: interpreter, sizer: &sizer)
            // One package can leave two records with its name spelled two ways.
            packages += found.filter {
                seen.insert("\($0.qualifier ?? "")\n" + PackageIdentity.normalizedName($0.name, manager: .pip)).inserted
            }
        }
        try Task.checkCancellation()
        if packages.isEmpty, discovery.sawPermissionDenial {
            denials.recordDenial()
        }
        try denials.throwIfNothingFoundBecauseDenied(foundNothing: packages.isEmpty)
        return packages
    }

    // MARK: - Private

    private func packagesFor(
        interpreter: PythonInterpreter,
        sizer: inout BoundedDirectorySizer
    ) async throws -> [Package] {
        try Task.checkCancellation()
        var found: [InstalledDistribution] = []
        for sitePackages in interpreter.sitePackages.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            found += try distributions(in: sitePackages)
        }

        // Names pip marked as asked for by the user. See `dependencyNames`.
        let requestedNames = Set(found.lazy
            .filter(\.info.requestedMarkerPresent)
            .map { PackageIdentity.normalizedName($0.info.name, manager: .pip) })

        var packages: [Package] = []
        for distribution in found {
            try Task.checkCancellation()
            packages.append(try await makePackage(
                distribution,
                requestedNames: requestedNames,
                interpreter: interpreter,
                sizer: &sizer
            ))
        }
        try Task.checkCancellation()
        return packages
    }

    private struct InstalledDistribution {
        let info: DistInfo
        let directory: URL
        let sitePackages: URL
    }

    /// Reads every package in one `site-packages` folder. An entry that can't
    /// be read is left out without affecting the others.
    private func distributions(in sitePackages: URL) throws -> [InstalledDistribution] {
        try Task.checkCancellation()
        let entries = denials.contents(of: sitePackages, using: directoryAccess)
            .sorted(by: { $0.path < $1.path })
        try Task.checkCancellation()

        // `.dist-info` first, so it wins when a package has left both behind.
        let readers: [(suffix: String, read: (URL) throws -> DistInfo)] = [
            (".dist-info", { try parser.parse(directory: $0, includingRecord: false) }),
            (".egg-info", parser.parseEggInfo(at:)),
        ]
        var result: [InstalledDistribution] = []
        for reader in readers {
            // pip renames a folder to start with `~` while it replaces a package.
            // One left behind by a failed update isn't an installed package.
            for entry in entries where entry.lastPathComponent.hasSuffix(reader.suffix)
                && !entry.lastPathComponent.hasPrefix("~") {
                try Task.checkCancellation()
                do {
                    let info = try reader.read(entry)
                    result.append(InstalledDistribution(
                        info: info,
                        directory: entry,
                        sitePackages: sitePackages
                    ))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    continue
                }
            }
        }
        return result
    }

    /// The packages `info` needs.
    ///
    /// Requirements of an optional extra ("pytest, if you want to run the
    /// tests") aren't real dependencies when the user installed that package
    /// for its own sake. When they didn't, the extra is the likely reason it is
    /// there (`uvicorn[standard]` brings `uvloop`), and the metadata doesn't say
    /// which extras were chosen, so the link is kept.
    private static func dependencyNames(
        of info: DistInfo,
        requestedNames: Set<String>
    ) -> [String] {
        info.requiresDist.compactMap { requirement in
            let name = PythonRequirement.distributionName(from: requirement)
            if PythonRequirement.needsExtra(requirement),
               requestedNames.contains(PackageIdentity.normalizedName(name, manager: .pip)) {
                return nil
            }
            return name
        }
    }

    private func makePackage(
        _ distribution: InstalledDistribution,
        requestedNames: Set<String>,
        interpreter: PythonInterpreter,
        sizer: inout BoundedDirectorySizer
    ) async throws -> Package {
        let distInfo = distribution.info
        let distInfoDir = distribution.directory
        let sitePackages = distribution.sitePackages
        try Task.checkCancellation()

        let executablePath = interpreter.executable.path
        let deps = Self.dependencyNames(of: distInfo, requestedNames: requestedNames)
        // Reading and checking every package's file list takes far longer than
        // reading the packages. With many environments it would use up the whole
        // time limit, and then no package would be listed at all.
        let sizeRoots = sizer.isSpent ? nil : try safeRecordRoots(
            try parser.parseRecordIfPresent(in: distInfoDir),
            sitePackages: sitePackages,
            interpreter: interpreter
        )
        let sizeBytes: Int64?
        if let sizeRoots, !sizeRoots.isEmpty {
            let installRoot = Self.installRoot(of: interpreter, holding: sitePackages)
            sizeBytes = try await sizer.measure(
                sizeRoots,
                constrainedTo: installRoot
            ).sizeBytes
        } else {
            sizeBytes = nil
        }

        return Package(
            id: "pip:\(executablePath):\(distInfo.name)",
            manager: .pip,
            qualifier: executablePath,
            name: distInfo.name,
            version: distInfo.version,
            installPath: distInfoDir,
            installedAt: directoryAccess.modificationDate(at: distInfoDir),
            installedAtConfidence: .medium,
            sizeBytes: sizeBytes,
            isExplicit: Self.isExplicit(distInfo),
            isReadOnly: interpreter.isSystem || Self.isOwnedByHomebrew(distInfo),
            dependencies: deps,
            lastSeen: Date(),
            summary: distInfo.summary
        )
    }

    /// The folder an interpreter's packages may put files in. Usually the one
    /// above its `bin`. Homebrew's Python keeps added packages outside its own
    /// folder, in `<prefix>/lib/python3.x/site-packages`, so there it is the prefix.
    private static func installRoot(of interpreter: PythonInterpreter, holding sitePackages: URL) -> URL {
        let own = interpreter.executable
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        if interpreter.kind != .homebrew || isContained(sitePackages, in: own) { return own }
        return sitePackages
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// Converts RECORD ownership entries into bounded file measurements. Relative
    /// `..` components are allowed only while they remain inside this interpreter's
    /// installation root (for example `../../../bin/tool`). Absolute paths and any
    /// escaping entry invalidate the whole measurement before filesystem access.
    /// Links that lead out of the root are caught by the measurement itself.
    private func safeRecordRoots(
        _ recordPaths: [String],
        sitePackages: URL,
        interpreter: PythonInterpreter
    ) throws -> [SizeRoot]? {
        guard !recordPaths.isEmpty else { return nil }
        let installRoot = Self.installRoot(of: interpreter, holding: sitePackages)
            .standardizedFileURL
        var seen: Set<String> = []
        var roots: [SizeRoot] = []

        for recordPath in recordPaths {
            try Task.checkCancellation()
            guard !(recordPath as NSString).isAbsolutePath,
                  !recordPath.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return nil }

            let candidate = sitePackages
                .appendingPathComponent(recordPath, isDirectory: false)
                .standardizedFileURL
            guard Self.isContained(candidate, in: installRoot) else { return nil }
            if seen.insert(candidate.path).inserted {
                roots.append(.file(candidate))
            }
        }
        try Task.checkCancellation()
        return roots
    }

    private static func isContained(_ candidate: URL, in root: URL) -> Bool {
        let rootComponents = root.standardizedFileURL.pathComponents
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        return candidateComponents.count >= rootComponents.count
            && candidateComponents.prefix(rootComponents.count).elementsEqual(rootComponents)
    }

    /// Homebrew installs some Python packages itself (for example `certifi`,
    /// `cffi`, `cryptography`, `pip` and `wheel` inside its Python formulae) and
    /// marks them with `INSTALLER` = `brew`. They belong to a formula, so
    /// removing them with pip would break it; treat them like system packages.
    static func isOwnedByHomebrew(_ distInfo: DistInfo) -> Bool {
        distInfo.installer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "brew"
    }

    /// Applies pip's `REQUESTED` marker contract without turning ambiguous
    /// legacy metadata into false dependency claims.
    ///
    /// Current pip writes `REQUESTED` for user-supplied requirements and omits
    /// it for dependencies, so absence is meaningful when `INSTALLER` says
    /// `pip`. Other installers do not necessarily follow that convention, and
    /// older metadata may omit `INSTALLER` entirely. Those unknown cases stay
    /// explicit: a false positive here merely asks the user to review a package,
    /// while a false dependency classification can hide it from cleanup review.
    private static func isExplicit(_ distInfo: DistInfo) -> Bool {
        if distInfo.requestedMarkerPresent { return true }
        if distInfo.installer?.lowercased() == "pip" { return false }
        return true
    }
}
