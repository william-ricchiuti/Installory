import Foundation

/// Discovers the extensions roots of installed editors.
///
/// Each candidate is the per-editor extensions directory in the user's home
/// directory. Discovery is purely additive: candidates that do not exist as
/// directories are ignored, and duplicates are removed.
struct EditorExtensionDiscovery {
    static func extensionRoots(
        homeDirectory: URL,
        grantedURLs: [URL] = [],
        directoryAccess: any DirectoryAccessProvider
    ) -> [URL] {
        var candidates: [URL] = []
        for relative in [".vscode/extensions", ".cursor/extensions"] {
            candidates.append(homeDirectory.appendingPathComponent(relative, isDirectory: true))
        }

        let allowed = PersonalFolderLinkCheck(home: homeDirectory, directoryAccess: directoryAccess)
            .withoutLinksToPersonalFolders(candidates, granted: grantedURLs)
        return LinkedFolders.existing(allowed, directoryAccess: directoryAccess)
    }
}

/// Inventories editor extensions — directories under an editor's extensions
/// root that each describe one installed extension.
///
/// The scanner is filesystem-only and never launches an editor CLI. Every
/// extension becomes a `.editorExtension` package row whose qualifier is the
/// owning extensions root. The name is the full `publisher.name` that editors
/// use to install and uninstall. It and the version come from each extension's
/// `package.json` when readable, falling back to the directory name.
///
/// Editors leave the old folder behind after an update or an uninstall and
/// delete it on a later start, noting it in `.obsolete`. Those folders are not
/// listed. If two copies of one extension remain, only the newest is.
public struct EditorExtensionScanner: PackageScanner, Sendable {
    public struct Limits: Sendable, Equatable {
        public let maximumExtensionRoots: Int
        public let maximumExtensionsPerRoot: Int
        public let maximumPackageJSONBytes: Int

        public init(
            maximumExtensionRoots: Int = 16,
            maximumExtensionsPerRoot: Int = 20_000,
            maximumPackageJSONBytes: Int = 4 * 1_024 * 1_024
        ) {
            self.maximumExtensionRoots = maximumExtensionRoots
            self.maximumExtensionsPerRoot = maximumExtensionsPerRoot
            self.maximumPackageJSONBytes = maximumPackageJSONBytes
        }

        public static let `default` = Limits()
    }

    public let manager: PackageManager = .editorExtension

    private let extensionRoots: [URL]
    private let directoryAccess: any DirectoryAccessProvider
    private let limits: Limits
    private let directorySizeLimits: DirectorySizeLimits
    private let now: @Sendable () -> Date
    private let denials = PermissionDenialRecorder()

    /// Discovers and uses every existing editor extensions root under the
    /// user's home directory.
    public init(
        homeDirectory: URL,
        environment: PackageManagerEnvironment = .current,
        grantedURLs: [URL] = [],
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        limits: Limits = .default,
        now: @Sendable @escaping () -> Date = { Date() }
    ) {
        let roots = EditorExtensionDiscovery.extensionRoots(
            homeDirectory: homeDirectory,
            grantedURLs: grantedURLs,
            directoryAccess: directoryAccess
        )
        self.init(
            extensionRoots: roots,
            directoryAccess: directoryAccess,
            limits: limits,
            directorySizeLimits: .default,
            now: now
        )
    }

    /// Uses exactly the given extensions roots (no discovery).
    public init(
        extensionRoots: [URL],
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        limits: Limits = .default,
        now: @Sendable @escaping () -> Date = { Date() }
    ) {
        self.init(
            extensionRoots: extensionRoots,
            directoryAccess: directoryAccess,
            limits: limits,
            directorySizeLimits: .default,
            now: now
        )
    }

    init(
        extensionRoots: [URL],
        directoryAccess: any DirectoryAccessProvider,
        limits: Limits,
        directorySizeLimits: DirectorySizeLimits,
        now: @Sendable @escaping () -> Date
    ) {
        self.extensionRoots = extensionRoots
        self.directoryAccess = directoryAccess
        self.limits = limits
        self.directorySizeLimits = directorySizeLimits
        self.now = now
    }

    public func isAvailable() async -> Bool {
        guard !Task.isCancelled else { return false }
        guard !extensionRoots.isEmpty, extensionRoots.count <= limits.maximumExtensionRoots else {
            return false
        }
        for root in extensionRoots {
            guard !Task.isCancelled else { return false }
            guard !LinkedFolders.existing([root], directoryAccess: directoryAccess).isEmpty else {
                continue
            }
            return !Task.isCancelled
        }
        return false
    }

    public var unavailableReason: String {
        "No editor extensions directory found or granted"
    }

    public func scan() async throws -> [Package] {
        try Task.checkCancellation()
        guard extensionRoots.count <= limits.maximumExtensionRoots else {
            throw EditorExtensionScannerError.tooManyExtensionRoots(extensionRoots.count)
        }

        denials.reset()
        let observationDate = now()
        var sizer = BoundedDirectorySizer(
            directoryAccess: directoryAccess,
            limits: directorySizeLimits
        )
        var packages: [Package] = []
        for (rootIndex, root) in extensionRoots.enumerated() {
            try await checkpoint(rootIndex)
            let rootChildren = try LinkedFolders.contents(
                of: root,
                recordingDenialsIn: denials,
                directoryAccess: directoryAccess
            )
            try Task.checkCancellation()
            guard rootChildren.count <= limits.maximumExtensionsPerRoot else {
                throw EditorExtensionScannerError.tooManyExtensionsPerRoot(root)
            }

            let obsolete = obsoleteFolderNames(in: root)
            var found: [FoundExtension] = []
            for (index, child) in rootChildren
                .sorted(by: { $0.standardizedFileURL.path < $1.standardizedFileURL.path })
                .enumerated() {
                try await checkpoint(index)
                let candidate = child.standardizedFileURL
                let name = candidate.lastPathComponent
                // Skip hidden entries (e.g. .obsolete, .install files).
                guard !name.hasPrefix("."), !obsolete.contains(name) else { continue }

                let metadata: FileSystemItemMetadata
                do {
                    metadata = try directoryAccess.metadata(at: candidate)
                } catch {
                    // One entry that vanished or can't be read doesn't hide the rest.
                    if ScanCoordinator.isPermissionDenied(error) { denials.recordDenial() }
                    continue
                }
                try Task.checkCancellation()
                guard metadata.kind == .directory, isRealChild(candidate, of: root) else { continue }
                found.append(try readExtension(at: candidate, in: root))
            }

            let installed = Self.newestCopies(of: found)
            let ids = Self.identifiers(for: installed.map(\.identity))
            for (index, item) in installed.enumerated() {
                try await checkpoint(index)
                let measuredSize = try await sizer.measure(
                    [.tree(item.directory)],
                    constrainedTo: root
                ).sizeBytes
                packages.append(Package(
                    id: id(root: root, name: ids[index]),
                    manager: .editorExtension,
                    qualifier: root.path,
                    name: item.identity.fullName,
                    version: item.identity.version,
                    installPath: item.directory,
                    installedAt: directoryAccess.modificationDate(at: item.directory),
                    installedAtConfidence: .medium,
                    sizeBytes: measuredSize,
                    isExplicit: true,
                    isReadOnly: false,
                    dependencies: [],
                    artifactPaths: nil,
                    lastSeen: observationDate,
                    summary: item.summary
                ))
            }
        }

        try Task.checkCancellation()
        try denials.throwIfNothingFoundBecauseDenied(foundNothing: packages.isEmpty)
        return packages
    }

    private struct FoundExtension {
        let directory: URL
        let identity: ExtensionIdentity
        let summary: String?
    }

    /// Folder names the editor has marked for deletion in `.obsolete`, a JSON
    /// object such as `{"ms-python.python-2026.1.0": true}`.
    private func obsoleteFolderNames(in root: URL) -> Set<String> {
        guard let data = try? boundedRegularFile(
                  at: root.appendingPathComponent(".obsolete"),
                  maximumBytes: limits.maximumPackageJSONBytes,
                  containedIn: root
              ),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        return Set(object.filter { ($0.value as? Bool) == true }.keys)
    }

    /// Keeps the newest copy of each extension, in the order they were found.
    private static func newestCopies(of found: [FoundExtension]) -> [FoundExtension] {
        var newest: [String: Int] = [:]
        for (index, item) in found.enumerated() {
            let key = item.identity.fullName.lowercased()
            if let current = newest[key],
               found[current].identity.version
                   .compare(item.identity.version, options: .numeric) != .orderedAscending {
                continue
            }
            newest[key] = index
        }
        return newest.values.sorted().map { found[$0] }
    }

    /// The last part of each row's id.
    ///
    /// This is the name without the publisher, as it has always been, because
    /// notes, pins and history are stored under it. Only when two publishers
    /// have an extension of the same name does each get its full name instead.
    private static func identifiers(for identities: [ExtensionIdentity]) -> [String] {
        let uses = Dictionary(grouping: identities) { $0.name.lowercased() }.mapValues(\.count)
        return identities.map { uses[$0.name.lowercased()] == 1 ? $0.name : $0.fullName }
    }

    /// Reads a single extension directory.
    ///
    /// Identity and version come from the extension's `package.json` when it is
    /// readable. Otherwise the directory name is used, split at a trailing
    /// version like `-1.2.3` when present.
    private func readExtension(at extensionDirectory: URL, in root: URL) throws -> FoundExtension {
        try Task.checkCancellation()
        let packageJSONURL = extensionDirectory.appendingPathComponent("package.json")
        let metadata = try? boundedRegularFile(
            at: packageJSONURL,
            maximumBytes: limits.maximumPackageJSONBytes,
            containedIn: root
        )
        try Task.checkCancellation()

        let parsed: ExtensionIdentity?
        if let data = metadata,
           let identity = ExtensionIdentityParser.parse(data) {
            parsed = identity
        } else {
            parsed = nil
        }

        // VS Code manifests often localize `displayName`/`description` as
        // `%key%` placeholders resolved from `package.nls.json`. Read that file
        // (bounded, same containment rules) only when a placeholder needs it.
        var localizedStrings: [String: String] = [:]
        if parsed?.needsLocalization == true {
            let nlsURL = extensionDirectory.appendingPathComponent("package.nls.json")
            if let nlsData = try? boundedRegularFile(
                at: nlsURL,
                maximumBytes: limits.maximumPackageJSONBytes,
                containedIn: root
            ) {
                localizedStrings = ExtensionIdentityParser.parseLocalizedStrings(nlsData)
            }
            try Task.checkCancellation()
        }

        return FoundExtension(
            directory: extensionDirectory,
            identity: parsed ?? ExtensionIdentity.fromDirectoryName(extensionDirectory.lastPathComponent),
            summary: parsed?.summary(localizedStrings: localizedStrings)
        )
    }

    private func id(root: URL, name: String) -> String {
        "\(manager.rawValue):\(root.path):\(name)"
    }

    private func boundedRegularFile(
        at url: URL,
        maximumBytes: Int,
        containedIn root: URL
    ) throws -> Data {
        try Task.checkCancellation()
        let standardized = url.standardizedFileURL
        let resolved = directoryAccess
            .resolvingSymlinks(at: standardized)
            .standardizedFileURL
        guard Self.isContained(resolved, in: directoryAccess.resolvingSymlinks(at: root)) else {
            throw EditorExtensionScannerError.unsafePath(standardized)
        }

        let metadata = try directoryAccess.metadata(at: standardized)
        guard metadata.kind == .regularFile,
              let logicalSize = metadata.logicalSizeBytes,
              logicalSize >= 0,
              maximumBytes >= 0,
              logicalSize <= Int64(maximumBytes) else {
            throw EditorExtensionScannerError.packageJSONExceedsLimit(standardized)
        }

        let data: Data
        do {
            data = try directoryAccess.data(
                contentsOf: standardized,
                maximumBytes: maximumBytes,
                from: .prefix
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw EditorExtensionScannerError.packageJSONExceedsLimit(standardized)
        }
        try Task.checkCancellation()
        guard data.count <= maximumBytes, Int64(data.count) == logicalSize else {
            throw EditorExtensionScannerError.packageJSONExceedsLimit(standardized)
        }
        return data
    }

    /// True when `url` really sits directly inside `root`, once any links in
    /// the path to `root` itself are followed.
    private func isRealChild(_ url: URL, of root: URL) -> Bool {
        Self.isDirectChild(
            directoryAccess.resolvingSymlinks(at: url),
            of: directoryAccess.resolvingSymlinks(at: root)
        )
    }

    private func checkpoint(_ index: Int) async throws {
        try Task.checkCancellation()
        if index > 0, index.isMultiple(of: 32) {
            await Task.yield()
            try Task.checkCancellation()
        }
    }

    private static func isContained(_ candidate: URL, in root: URL) -> Bool {
        let rootComponents = root.standardizedFileURL.pathComponents
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        return candidateComponents.count >= rootComponents.count
            && candidateComponents.prefix(rootComponents.count).elementsEqual(rootComponents)
    }

    private static func isDirectChild(_ candidate: URL, of parent: URL) -> Bool {
        candidate.standardizedFileURL.deletingLastPathComponent().standardizedFileURL.path
            == parent.standardizedFileURL.path
    }
}

enum EditorExtensionScannerError: Swift.Error, Equatable, Sendable {
    case unsafePath(URL)
    case packageJSONExceedsLimit(URL)
    case tooManyExtensionRoots(Int)
    case tooManyExtensionsPerRoot(URL)
}

/// The identity of an editor extension: its name, publisher and version.
struct ExtensionIdentity: Sendable, Equatable {
    let name: String
    let version: String
    /// `package.json` `displayName`, possibly a `%key%` localization placeholder.
    var displayName: String? = nil
    /// `package.json` `description`, possibly a `%key%` localization placeholder.
    var description: String? = nil
    /// `package.json` `publisher`.
    var publisher: String? = nil

    /// `publisher.name`, the form editors need to install or uninstall it.
    /// A name taken from the folder already includes the publisher.
    var fullName: String {
        guard let publisher, !publisher.isEmpty else { return name }
        return "\(publisher).\(name)"
    }

    /// True when `displayName` or `description` is a `%key%` placeholder.
    var needsLocalization: Bool {
        [displayName, description].contains { $0.map(Self.isPlaceholder) ?? false }
    }

    /// A one-line summary for display: the description when present, otherwise
    /// the display name. Placeholders are resolved through `localizedStrings`
    /// and dropped when unresolved.
    func summary(localizedStrings: [String: String] = [:]) -> String? {
        let resolvedDescription = Self.resolve(description, in: localizedStrings)
        let resolvedDisplayName = Self.resolve(displayName, in: localizedStrings)
        let chosen = resolvedDescription ?? resolvedDisplayName
        guard let chosen else { return nil }
        let collapsed = chosen
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count > 500 {
            return String(collapsed.prefix(499)) + "…"
        }
        return collapsed
    }

    private static func isPlaceholder(_ value: String) -> Bool {
        value.count >= 3 && value.hasPrefix("%") && value.hasSuffix("%")
    }

    private static func resolve(_ value: String?, in strings: [String: String]) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard isPlaceholder(trimmed) else { return trimmed }
        let key = String(trimmed.dropFirst().dropLast())
        guard let localized = strings[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !localized.isEmpty,
              !isPlaceholder(localized) else {
            return nil
        }
        return localized
    }

    /// Splits a folder name such as `ms-python.python-2026.2.0-darwin-arm64`
    /// into the extension's full name and version, dropping the platform.
    static func fromDirectoryName(_ directoryName: String) -> ExtensionIdentity {
        let parts = directoryName.split(separator: "-", omittingEmptySubsequences: false)
        let isVersion: (Substring) -> Bool = { part in
            let numbers = part.split(separator: ".", omittingEmptySubsequences: false)
            return numbers.count >= 3 && numbers.prefix(2).allSatisfy { Int($0) != nil }
        }
        if let index = parts.indices.dropFirst().last(where: { isVersion(parts[$0]) }) {
            return ExtensionIdentity(
                name: parts[..<index].joined(separator: "-"),
                version: String(parts[index])
            )
        }
        // A trailing number that isn't a full version is still not part of the name.
        if parts.count > 1, parts.last?.first?.isNumber == true {
            return ExtensionIdentity(name: parts.dropLast().joined(separator: "-"), version: "")
        }
        return ExtensionIdentity(name: directoryName, version: "")
    }
}

/// Minimal `package.json` reader for extension identity.
///
/// Only the `name`, `version`, `displayName`, `description`, and `publisher`
/// string fields are extracted via Foundation's JSON parser; nothing else is
/// interpreted.
enum ExtensionIdentityParser {
    static func parse(_ data: Data) -> ExtensionIdentity? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard let name = object["name"] as? String, !name.isEmpty else { return nil }
        let version = (object["version"] as? String) ?? ""
        return ExtensionIdentity(
            name: name,
            version: version,
            displayName: object["displayName"] as? String,
            description: object["description"] as? String,
            publisher: object["publisher"] as? String
        )
    }

    /// Reads the flat string table from `package.nls.json`. Non-string values
    /// (VS Code also allows `{ "message": …, "comment": … }`) use `message`.
    static func parseLocalizedStrings(_ data: Data) -> [String: String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var result: [String: String] = [:]
        for (key, value) in object {
            if let string = value as? String {
                result[key] = string
            } else if let nested = value as? [String: Any], let message = nested["message"] as? String {
                result[key] = message
            }
        }
        return result
    }
}
