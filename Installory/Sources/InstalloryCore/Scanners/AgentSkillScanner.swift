import Foundation

/// Discovers the directories that may contain agent skills.
///
/// Skill roots are tool-specific (Claude Code, Codex, Cursor, Gemini, opencode,
/// shared `~/.agents`)
/// plus project-level `.claude/skills` and `.agents/skills` directories inside
/// directories the user has granted access to. Discovery is purely additive:
/// candidates that do not exist as directories are ignored, and duplicates are
/// removed.
struct AgentSkillDiscovery {
    static func skillRoots(
        homeDirectory: URL,
        grantedURLs: [URL],
        directoryAccess: any DirectoryAccessProvider
    ) -> [URL] {
        var candidates: [URL] = []
        for relative in [
            ".claude/skills", ".agents/skills",
            ".config/opencode/skills", ".config/opencode/skill", ".opencode/skills",
            ".codex/skills", ".cursor/skills", ".gemini/skills",
        ] {
            candidates.append(homeDirectory.appendingPathComponent(relative, isDirectory: true))
        }
        for granted in grantedURLs {
            candidates.append(granted.appendingPathComponent(".claude/skills", isDirectory: true))
            candidates.append(granted.appendingPathComponent(".agents/skills", isDirectory: true))
        }

        let allowed = PersonalFolderLinkCheck(home: homeDirectory, directoryAccess: directoryAccess)
            .withoutLinksToPersonalFolders(candidates, granted: grantedURLs)
        return LinkedFolders.existing(allowed, directoryAccess: directoryAccess)
    }
}

/// Inventories agent skills — directories and symlinks under an agent's skills
/// root that describe reusable capabilities.
///
/// The scanner is filesystem-only and never executes an agent CLI or shell
/// command. Every skill becomes a `.agentSkill` package row whose qualifier is
/// the owning tool root. Skills are plain leaf entries, so no dependency
/// parsing is performed; see ``AgentStackAnalysis`` for review aggregation.
public struct AgentSkillScanner: PackageScanner, Sendable {
    public struct Limits: Sendable, Equatable {
        public let maximumSkillRoots: Int
        public let maximumSkillsPerRoot: Int
        public let maximumManifestBytes: Int

        public init(
            maximumSkillRoots: Int = 64,
            maximumSkillsPerRoot: Int = 5_000,
            maximumManifestBytes: Int = 64 * 1_024
        ) {
            self.maximumSkillRoots = maximumSkillRoots
            self.maximumSkillsPerRoot = maximumSkillsPerRoot
            self.maximumManifestBytes = maximumManifestBytes
        }

        public static let `default` = Limits()
    }

    public let manager: PackageManager = .agentSkill

    private let skillRoots: [URL]
    private let directoryAccess: any DirectoryAccessProvider
    private let limits: Limits
    private let directorySizeLimits: DirectorySizeLimits
    private let homeDirectory: URL
    private let grantedURLs: [URL]
    private let now: @Sendable () -> Date
    private let denials = PermissionDenialRecorder()

    /// Discovers and uses every granted/existing agent skills root under the
    /// user's home directory plus project-level skills roots inside granted URLs.
    public init(
        homeDirectory: URL,
        environment: PackageManagerEnvironment = .current,
        grantedURLs: [URL] = [],
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        limits: Limits = .default,
        now: @Sendable @escaping () -> Date = { Date() }
    ) {
        let roots = AgentSkillDiscovery.skillRoots(
            homeDirectory: homeDirectory,
            grantedURLs: grantedURLs,
            directoryAccess: directoryAccess
        )
        self.init(
            skillRoots: roots,
            directoryAccess: directoryAccess,
            limits: limits,
            directorySizeLimits: .default,
            homeDirectory: homeDirectory,
            grantedURLs: grantedURLs,
            now: now
        )
    }

    /// Uses exactly the given skill roots (no discovery).
    public init(
        skillRoots: [URL],
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        limits: Limits = .default,
        now: @Sendable @escaping () -> Date = { Date() }
    ) {
        self.init(
            skillRoots: skillRoots,
            directoryAccess: directoryAccess,
            limits: limits,
            directorySizeLimits: .default,
            now: now
        )
    }

    init(
        skillRoots: [URL],
        directoryAccess: any DirectoryAccessProvider,
        limits: Limits,
        directorySizeLimits: DirectorySizeLimits,
        homeDirectory: URL = UserHome.directory,
        grantedURLs: [URL] = [],
        now: @Sendable @escaping () -> Date
    ) {
        self.skillRoots = skillRoots
        self.directoryAccess = directoryAccess
        self.limits = limits
        self.directorySizeLimits = directorySizeLimits
        self.homeDirectory = homeDirectory
        self.grantedURLs = grantedURLs
        self.now = now
    }

    public func isAvailable() async -> Bool {
        guard !Task.isCancelled else { return false }
        guard !skillRoots.isEmpty, skillRoots.count <= limits.maximumSkillRoots else {
            return false
        }
        for root in skillRoots {
            guard !Task.isCancelled else { return false }
            guard !LinkedFolders.existing([root], directoryAccess: directoryAccess).isEmpty else {
                continue
            }
            return !Task.isCancelled
        }
        return false
    }

    public var unavailableReason: String {
        "No agent skills directory found or granted"
    }

    public func scan() async throws -> [Package] {
        try Task.checkCancellation()
        guard skillRoots.count <= limits.maximumSkillRoots else {
            throw AgentSkillScannerError.tooManySkillRoots(skillRoots.count)
        }

        denials.reset()
        let observationDate = now()
        var sizer = BoundedDirectorySizer(
            directoryAccess: directoryAccess,
            limits: directorySizeLimits
        )
        var packages: [Package] = []

        for (rootIndex, root) in skillRoots.enumerated() {
            try await checkpoint(rootIndex)
            let rootChildren = try LinkedFolders.contents(
                of: root,
                recordingDenialsIn: denials,
                directoryAccess: directoryAccess
            )
            try Task.checkCancellation()
            guard rootChildren.count <= limits.maximumSkillsPerRoot else {
                throw AgentSkillScannerError.tooManySkillsPerRoot(root)
            }

            for (index, child) in rootChildren
                .sorted(by: { $0.standardizedFileURL.path < $1.standardizedFileURL.path })
                .enumerated() {
                try await checkpoint(index)
                let candidate = child.standardizedFileURL
                let name = candidate.lastPathComponent
                // Skip hidden entries and the conventional "skills.disabled" bucket.
                guard !name.hasPrefix("."), name != "skills.disabled" else { continue }

                let metadata: FileSystemItemMetadata
                do {
                    metadata = try directoryAccess.metadata(at: candidate)
                } catch {
                    // One entry that vanished or can't be read doesn't hide the rest.
                    if ScanCoordinator.isPermissionDenied(error) { denials.recordDenial() }
                    continue
                }
                try Task.checkCancellation()
                switch metadata.kind {
                case .regularFile, .other:
                    continue
                case .symbolicLink:
                    packages.append(symlinkPackage(
                        link: candidate,
                        in: root,
                        observationDate: observationDate
                    ))
                case .directory:
                    guard isRealChild(candidate, of: root) else { continue }
                    packages.append(
                        try await directoryPackage(
                            for: candidate,
                            in: root,
                            observationDate: observationDate,
                            sizer: &sizer
                        )
                    )
                }
            }
        }

        try Task.checkCancellation()
        try denials.throwIfNothingFoundBecauseDenied(foundNothing: packages.isEmpty)
        return packages
    }

    /// Builds a row for a symbolic-link skill entry.
    ///
    /// The link itself is the inventory path. Its resolved target is recorded
    /// in `artifactPaths` so the UI can show where it points.
    private func symlinkPackage(
        link: URL,
        in root: URL,
        observationDate: Date
    ) -> Package {
        let resolved = directoryAccess
            .resolvingSymlinks(at: link)
            .standardizedFileURL
        let targetIsReachable = directoryAccess.fileExists(at: link)
        let artifactPaths = [resolved.path]
        // Installers that keep one copy in `~/.agents/skills` link to it from
        // each agent's folder, so read the description through the link.
        let frontmatter = targetIsReachable
            ? manifest(at: resolved.appendingPathComponent("SKILL.md")).data.map(SkillManifestParser.parse)
            : nil

        // A dangling symlink cannot be reached through `installPath` (the target
        // is missing), so `installPath` is nil while `artifactPaths` still
        // records where the link points. `AgentStackAnalysis` flags the row as
        // broken by the combination of nil `installPath` and non-empty
        // `artifactPaths`.
        return Package(
            id: id(root: root, name: link.lastPathComponent),
            manager: .agentSkill,
            qualifier: root.path,
            name: link.lastPathComponent,
            version: frontmatter?.version ?? "",
            installPath: targetIsReachable ? link : nil,
            installedAt: directoryAccess.modificationDate(at: link),
            installedAtConfidence: .medium,
            sizeBytes: nil,
            isExplicit: true,
            isReadOnly: false,
            dependencies: [],
            artifactPaths: artifactPaths,
            lastSeen: observationDate,
            summary: frontmatter?.summary
        )
    }

    /// Builds a row for a real skill directory.
    ///
    /// A directory with a readable `SKILL.md` becomes a full row. A directory
    /// without a manifest is still inventoried (so it shows up for review) with
    /// a nil `installPath`, which ``AgentStackAnalysis`` classifies as missing
    /// a manifest.
    private func directoryPackage(
        for skillDirectory: URL,
        in root: URL,
        observationDate: Date,
        sizer: inout BoundedDirectorySizer
    ) async throws -> Package {
        try Task.checkCancellation()
        let manifest = self.manifest(at: skillDirectory.appendingPathComponent("SKILL.md"))
        try Task.checkCancellation()

        let measuredSize = try await sizer.measure(
            [.tree(skillDirectory)],
            constrainedTo: root
        ).sizeBytes

        let frontmatter = manifest.data.map(SkillManifestParser.parse)
        return Package(
            id: id(root: root, name: skillDirectory.lastPathComponent),
            manager: .agentSkill,
            qualifier: root.path,
            name: skillDirectory.lastPathComponent,
            version: frontmatter?.version ?? "",
            installPath: manifest.isPresent ? skillDirectory : nil,
            installedAt: directoryAccess.modificationDate(at: skillDirectory),
            installedAtConfidence: .medium,
            sizeBytes: measuredSize,
            isExplicit: true,
            isReadOnly: false,
            dependencies: [],
            artifactPaths: nil,
            lastSeen: observationDate,
            summary: frontmatter?.summary
        )
    }

    private func id(root: URL, name: String) -> String {
        "\(manager.rawValue):\(root.path):\(name)"
    }

    /// Reads a skill's `SKILL.md`, following it if it's a link.
    ///
    /// `isPresent` is true whenever there is a file to read, so a skill isn't
    /// reported as broken just because Installory chose not to open it: a file
    /// kept in Documents or another personal folder is left alone, unless the
    /// user allowed that place itself.
    private func manifest(at url: URL) -> (isPresent: Bool, data: Data?) {
        let target = directoryAccess.resolvingSymlinks(at: url).standardizedFileURL
        guard target.lastPathComponent.lowercased().hasSuffix(".md") || target.path == url.standardizedFileURL.path else {
            return (false, nil)
        }
        let links = PersonalFolderLinkCheck(home: homeDirectory, directoryAccess: directoryAccess)
        guard !links.isLeftAlone(target, granted: grantedURLs) else {
            return (directoryAccess.fileExists(at: target), nil)
        }
        guard let metadata = try? directoryAccess.metadata(at: target),
              metadata.kind == .regularFile,
              let logicalSize = metadata.logicalSizeBytes,
              logicalSize >= 0,
              logicalSize <= Int64(limits.maximumManifestBytes) else { return (false, nil) }
        guard let data = try? directoryAccess.data(
                  contentsOf: target,
                  maximumBytes: limits.maximumManifestBytes,
                  from: .prefix
              ),
              Int64(data.count) == logicalSize else { return (false, nil) }
        return (true, data)
    }

    /// True when `url` really sits directly inside `root`, once any links in
    /// the path to `root` itself are followed.
    private func isRealChild(_ url: URL, of root: URL) -> Bool {
        directoryAccess.resolvingSymlinks(at: url).standardizedFileURL
            .deletingLastPathComponent().standardizedFileURL.path
            == directoryAccess.resolvingSymlinks(at: root).standardizedFileURL.path
    }

    private func checkpoint(_ index: Int) async throws {
        try Task.checkCancellation()
        if index > 0, index.isMultiple(of: 32) {
            await Task.yield()
            try Task.checkCancellation()
        }
    }
}

enum AgentSkillScannerError: Swift.Error, Equatable, Sendable {
    case tooManySkillRoots(Int)
    case tooManySkillsPerRoot(URL)
}

/// Minimal YAML frontmatter parser for `SKILL.md` manifests.
///
/// Only the `name`, `description`, and `version` scalar keys in the opening
/// `---` block are extracted. Values may be bare or single/double-quoted, or a
/// folded/literal block scalar (`>` / `|`) whose indented lines are joined
/// with spaces; lists are ignored.
enum SkillManifestParser {
    /// Upper bound on a stored skill summary, so a runaway frontmatter value
    /// cannot bloat the inventory row.
    static let maximumSummaryCharacters = 500

    struct Manifest: Sendable, Equatable {
        var name: String?
        var description: String?
        var version: String?

        /// The description as a single trimmed line suitable for display, or
        /// nil when absent or blank.
        var summary: String? {
            guard let description else { return nil }
            let collapsed = description
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !collapsed.isEmpty else { return nil }
            if collapsed.count > SkillManifestParser.maximumSummaryCharacters {
                return String(collapsed.prefix(SkillManifestParser.maximumSummaryCharacters - 1)) + "…"
            }
            return collapsed
        }
    }

    static func parse(_ data: Data) -> Manifest {
        guard let text = String(data: data, encoding: .utf8) else { return Manifest() }
        return parse(text)
    }

    static func parse(_ text: String) -> Manifest {
        let text = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        // Split on newline characters, treating a Windows line ending as one.
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---" else {
            return Manifest()
        }
        lines.removeFirst()

        var manifest = Manifest()
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { break }
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            var value = trimmed[trimmed.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            if ["|", ">", "|-", ">-", "|+", ">+"].contains(removingComment(from: value)) {
                // Block scalar: consume the following indented lines.
                var parts: [String] = []
                while index < lines.count {
                    let next = lines[index]
                    let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty { index += 1; continue }
                    guard next.first == " " || next.first == "\t" else { break }
                    parts.append(nextTrimmed)
                    index += 1
                }
                value = parts.joined(separator: " ")
            } else {
                // A plain or quoted value can wrap onto indented lines.
                while !value.isEmpty, index < lines.count,
                      let first = lines[index].first, first == " " || first == "\t" {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    guard !next.isEmpty else { break }
                    value += " " + next
                    index += 1
                }
                value = unquoted(value)
            }

            switch key {
            case "name": manifest.name = value
            case "description": manifest.description = value
            case "version": manifest.version = value
            default: continue
            }
        }
        return manifest
    }

    /// The text inside the quotes of a quoted value, or a plain value without
    /// its trailing comment. A `#` inside quotes is part of the text.
    private static func unquoted(_ value: String) -> String {
        guard let quote = value.first, quote == "\"" || quote == "'" else {
            return removingComment(from: value)
        }
        let body = value.dropFirst()
        var index = body.startIndex
        var result = ""
        while index < body.endIndex {
            let character = body[index]
            let following = body.index(after: index)
            let next = following < body.endIndex ? body[following] : nil
            if quote == "\"", character == "\\", let next, next == "\"" || next == "\\" {
                result.append(next)
                index = body.index(after: following)
            } else if quote == "'", character == "'", next == "'" {
                result.append("'")
                index = body.index(after: following)
            } else if character == quote {
                return result.trimmingCharacters(in: .whitespaces)
            } else {
                result.append(character)
                index = following
            }
        }
        // No closing quote: show the value as written.
        return removingComment(from: value)
    }

    private static func removingComment(from value: String) -> String {
        guard let comment = value.range(of: " #") else { return value }
        return String(value[..<comment.lowerBound]).trimmingCharacters(in: .whitespaces)
    }
}
