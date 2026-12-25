import Foundation

/// The output of `ReinstallScriptGenerator.generate(missing:)`.
///
/// Return type decision: this is a new type rather than reusing `GeneratedScript` because
/// `GeneratedScript`'s `skippedReadOnly` and `warnedDenylisted` fields are uninstall-specific
/// and have no meaning in a reinstall context.
public struct GeneratedReinstallScript: Sendable {
    /// Complete shell script text, to read or save as a file. To paste it into Terminal,
    /// use ``pasteableText``.
    public let scriptText: String

    /// The script in a form that can be pasted straight into Terminal. Use this for
    /// "Copy"; show and save `scriptText`.
    public var pasteableText: String { shellPasteableText(for: scriptText) }

    public init(scriptText: String) {
        self.scriptText = scriptText
    }
}

/// Generates a shell script that reinstalls packages that were recorded in a snapshot
/// but are no longer present in the live inventory.
///
/// This is a pure value: it reads `[MissingPackage]` and produces a script string.
/// It never touches the filesystem, spawns a process, or accesses the database.
///
/// No snapshot is captured before calling this method — reinstalling is additive,
/// not destructive, so the snapshot-before-action rule does not apply.
///
/// No denylist filtering is applied — the denylist governs removal; reinstalling
/// a common essential is harmless.
///
/// Version fidelity per manager:
/// - pip / npm / pipx / gem: pins the exact recorded version. Without one, a note.
/// - npm rows from pnpm or Bun: `pnpm add -g` or `bun add -g`.
/// - pip on a Homebrew or uv Python: emits guidance, because pip refuses to change those.
/// - uv: emits manual-review guidance because snapshots do not retain full receipts.
/// - cargo: preserves the recorded registry, git revision, or local path; registry
///   installs also pin the recorded version.
/// - brew / brewCask: cannot pin; installs the current version. An inline comment
///   names the recorded version so the user can assess the difference.
/// - mas: no CLI reinstall path; emits a comment directing the user to the App Store.
public struct ReinstallScriptGenerator: Sendable {
    public init() {}

    /// - Parameter onAnotherMac: True when the list comes from a setup saved on another
    ///   Mac (or before a big Python, Node or Ruby upgrade). The recorded folders don't
    ///   exist here then, so pip, npm and gem lines use whichever `python3`, `npm` and
    ///   `gem` Terminal finds.
    public func generate(missing: [MissingPackage], onAnotherMac: Bool = false) -> GeneratedReinstallScript {
        guard onAnotherMac else { return generate(missing: missing, moves: [:]) }
        var seen: Set<String> = []
        let portable = missing.compactMap { entry -> MissingPackage? in
            // pnpm and Bun commands don't name a folder, so those rows stay as they are.
            guard [.pip, .npm, .gem].contains(entry.manager),
                  ManagerBinaryResolver.otherNodeManager(forQualifier: entry.package.qualifier) == nil
            else { return entry }
            let package = SnapshotPackage(
                name: entry.package.name,
                version: entry.package.version,
                qualifier: nil,
                isExplicit: entry.package.isExplicit
            )
            let result = MissingPackage(manager: entry.manager, package: package)
            return seen.insert(result.id).inserted ? result : nil
        }
        return generate(missing: portable, moves: [:], note: [
            "#",
            "# This list may come from another Mac, so pip, npm and gem lines use the",
            "# python3, npm and gem that Terminal finds on this one.",
        ])
    }

    /// Generates a restore script for a set of packages that are about to be
    /// removed (or were just removed). Adapts live `Package` rows into the
    /// `MissingPackage` shape used by `generate(missing:)`, so the same fidelity
    /// rules apply. This is the "how to put it back" companion to a cleanup script.
    ///
    /// - Parameter cleanup: The cleanup script this one undoes. Needed to put back what
    ///   that script moves to the Trash.
    public func generate(
        removing packages: [Package],
        cleanup: GeneratedScript? = nil
    ) -> GeneratedReinstallScript {
        var moves: [String: [(from: String, to: String)]] = [:]
        var missing: [MissingPackage] = []
        for package in packages {
            let name: String
            switch package.manager {
            case .npm: name = ScriptGenerator.npmGlobalName(for: package)
            case .editorExtension: name = ScriptGenerator.editorExtensionID(for: package)
            default: name = package.name
            }
            let entry = MissingPackage(
                manager: package.manager,
                package: SnapshotPackage(
                    name: name,
                    version: package.version,
                    qualifier: package.qualifier,
                    isExplicit: package.isExplicit
                )
            )
            if let source = ScriptGenerator.trashSource(for: package),
               let destination = cleanup?.trashDestinations[source] {
                if moves[entry.id]?.contains(where: { $0.to == source }) == true { continue }
                moves[entry.id, default: []].append((from: destination, to: source))
                if moves[entry.id]!.count > 1 { continue }
            }
            missing.append(entry)
        }
        return generate(missing: missing, moves: moves)
    }

    private func generate(
        missing: [MissingPackage],
        moves: [String: [(from: String, to: String)]],
        note: [String] = []
    ) -> GeneratedReinstallScript {
        var header: [String] = []
        appendHeader(to: &header)
        header.append(contentsOf: note)
        var out: [String] = []
        appendManagerSections(missing: missing, moves: moves, to: &out)
        return GeneratedReinstallScript(
            scriptText: assembleStepScript(header: header, body: out)
        )
    }

    // MARK: - Header

    private func appendHeader(to out: inout [String]) {
        let fmt = makeISO8601Formatter()
        out.append("#!/usr/bin/env bash")
        out.append("# Generated by Installory on \(fmt.string(from: Date()))")
        out.append("# Review every line before running. You can run this script manually")
        out.append("# in Terminal — Installory does not execute it for you.")
    }

    // MARK: - Manager sections

    private static let managerOrder: [PackageManager] = [
        .brew, .brewCask, .pip, .npm, .pipx, .uv, .cargo, .gem, .mas, .agentSkill,
        .agentCli, .editorExtension,
    ]

    private func appendManagerSections(
        missing: [MissingPackage],
        moves: [String: [(from: String, to: String)]],
        to out: inout [String]
    ) {
        let handledSet = Set(Self.managerOrder)

        for manager in Self.managerOrder {
            let pkgs = missing.filter { $0.manager == manager }
            guard !pkgs.isEmpty else { continue }
            appendSection(manager: manager, packages: pkgs, moves: moves, to: &out)
        }

        let extra = Set(missing.map { $0.manager })
            .subtracting(handledSet)
            .sorted { $0.rawValue < $1.rawValue }
        for manager in extra {
            let pkgs = missing.filter { $0.manager == manager }
            appendSection(manager: manager, packages: pkgs, moves: moves, to: &out)
        }
    }

    private func appendSection(
        manager: PackageManager,
        packages: [MissingPackage],
        moves: [String: [(from: String, to: String)]],
        to out: inout [String]
    ) {
        func append(_ mp: MissingPackage, header: String) {
            let group = shellGroupLabel(fromHeader: header)
            guard let itemMoves = moves[mp.id] else {
                appendInstallLine(for: mp, group: group, to: &out)
                return
            }
            for move in itemMoves {
                let original = shellArgument(move.to)
                // Never move into or over something that is there again already.
                out.append(contentsOf: shellStepLines(
                    command: "[ ! -e \(original) ] && [ ! -L \(original) ] && mv \(move.from) \(original)",
                    label: "\(group): \(mp.package.name)"
                ))
            }
        }
        if manager.groupsByQualifier {
            let byQualifier = Dictionary(grouping: packages) { $0.package.qualifier ?? "" }
            for qualifier in byQualifier.keys.sorted() {
                let pkgs = byQualifier[qualifier]!
                out.append("")
                let header = qualifiedSectionHeader(for: manager, qualifier: qualifier)
                out.append(header)
                for mp in pkgs { append(mp, header: header) }
            }
        } else {
            out.append("")
            let header = sectionHeader(for: manager)
            out.append(header)
            let orderedPackages = manager == .pipx || manager == .uv
                ? packages.sorted(by: pipxPackageOrder)
                : packages
            for mp in orderedPackages { append(mp, header: header) }
        }
    }

    private func qualifiedSectionHeader(for manager: PackageManager, qualifier: String) -> String {
        guard !qualifier.isEmpty else { return sectionHeader(for: manager) }
        let commentQualifier = shellCommentText(qualifier)
        switch manager {
        case .pip: return "# === pip (interpreter: \(commentQualifier)) ==="
        case .npm: return "# === npm (global: \(commentQualifier)) ==="
        case .gem: return "# === Ruby Gems (\(commentQualifier)) ==="
        case .agentSkill: return "# === Agent Skills (\(commentQualifier)) ==="
        case .agentCli: return "# === Agent CLIs (\(commentQualifier)) ==="
        case .editorExtension: return "# === Editor Extensions (\(commentQualifier)) ==="
        default:   return sectionHeader(for: manager)
        }
    }

    private func appendInstallLine(for mp: MissingPackage, group: String, to out: inout [String]) {
        let label = "\(group): \(mp.package.name)"
        /// A note for the reader of the script, plus a line that shows when it runs, so
        /// something that can't be put back is never passed over in silence.
        func appendManual(_ comment: String) {
            out.append(comment)
            out.append(shellNoticeLine(
                "Not restored: \(mp.package.name) \(mp.package.version) (\(group)). The script has a note about it."
            ))
        }
        func appendCommand(_ command: String) {
            out.append(contentsOf: shellStepLines(command: command, label: label))
        }
        if mp.package.name.hasPrefix("-") {
            appendManual("# \(shellCommentText(mp.package.name)): this name starts with \"-\", so a command would read it as an option.")
            return
        }
        // `npm link` and hand-made packages have no version on record. The registry's package
        // of that name may be somebody else's, so don't install it unasked.
        let version = mp.package.version.trimmingCharacters(in: .whitespacesAndNewlines)
        if [.pip, .npm, .pipx, .cargo, .gem].contains(mp.manager), version.isEmpty || version == "unknown" {
            appendManual(
                "# \(shellCommentText(mp.package.name)): no version was recorded, so it may have come from a "
                    + "folder on this Mac and not from the public package list. Install it again by hand."
            )
            return
        }
        switch mp.manager {
        case .mas:
            appendManual("# \(shellCommentText(mp.package.name)): reinstall from the Mac App Store (no CLI reinstall path)")

        case .brew:
            let cmd = "brew install \(shellArgument(mp.package.name))"
            out.append("# snapshot recorded \(shellCommentText(mp.package.version)); Homebrew installs the current version")
            appendCommand(cmd)

        case .brewCask:
            let cmd = "brew install --cask \(shellArgument(mp.package.name))"
            out.append("# snapshot recorded \(shellCommentText(mp.package.version)); Homebrew installs the current version")
            appendCommand(cmd)

        case .pip:
            let interpreter = mp.package.qualifier ?? "python3"
            let spec = "\(mp.package.name)==\(mp.package.version)"
            if ScriptGenerator.isProtectedPython(mp.package.qualifier) {
                appendManual(
                    "# \(shellCommentText(spec)): Homebrew and uv stop pip from changing their own Python "
                        + "(PEP 668). For a command-line tool, use pipx or uv instead. To force it: "
                        + shellCommentText("\(shellArgument(interpreter)) -m pip install --break-system-packages \(shellArgument(spec))")
                )
                return
            }
            let cmd = "\(shellArgument(interpreter)) -m pip install \(shellArgument(spec))"
            appendCommand(cmd)

        case .npm:
            let spec = "\(mp.package.name)@\(mp.package.version)"
            if let owner = ManagerBinaryResolver.otherNodeManager(forQualifier: mp.package.qualifier) {
                appendCommand("\(owner.rawValue) add -g \(shellArgument(spec))")
                return
            }
            let cmd = ManagerBinaryResolver.npmGlobalCommand(
                "install",
                target: spec,
                qualifier: mp.package.qualifier
            )
            appendCommand(cmd)

        case .pipx:
            let spec = "\(mp.package.name)==\(mp.package.version)"
            let target = PipxEnvironmentIdentity.reinstallTarget(
                distributionName: mp.package.name,
                qualifier: mp.package.qualifier
            )
            switch target {
            case .base:
                appendCommand("pipx install \(shellArgument(spec))")
            case .suffixed(let suffix):
                let suffixOption = shellArgument("--suffix=\(suffix)")
                appendCommand("pipx install \(shellArgument(spec)) \(suffixOption)")
            case .manualReview:
                let recordedEnvironment = mp.package.qualifier
                    .map(shellCommentText) ?? "no recorded environment path"
                appendManual(
                    "# Manual review required: cannot safely derive pipx --suffix for "
                        + "\(shellCommentText(spec)) from \(recordedEnvironment); "
                        + "no install command generated."
                )
            }

        case .uv:
            let recordedEnvironment = mp.package.qualifier
                .map(shellCommentText) ?? "no recorded environment path"
            appendManual(
                "# Manual review required: uv tool \(shellCommentText(mp.package.name)) "
                    + "\(shellCommentText(mp.package.version)) was recorded at "
                    + "\(recordedEnvironment), but its full install receipt is not in the snapshot; "
                    + "no install command generated."
            )
            out.append(
                "#   If it came from PyPI, this puts it back: uv tool install "
                    + shellCommentText(shellArgument("\(mp.package.name)==\(mp.package.version)"))
            )

        case .cargo:
            // Older lists can still hold the sign-in from a private address.
            let address = mp.package.qualifier.map(ExportText.withoutCredentials)
            guard let source = CargoRestoreSource(recordedSource: address) else {
                let recordedSource = address
                    .map(shellCommentText) ?? "no recorded source"
                appendManual(
                    "# Manual review required: cannot faithfully restore Cargo package "
                        + "\(shellCommentText(mp.package.name)) \(shellCommentText(mp.package.version)) "
                        + "from \(recordedSource); no install command generated."
                )
                return
            }
            appendCommand(
                source.installCommand(
                    packageName: mp.package.name,
                    version: mp.package.version
                )
            )

        case .gem:
            let gem = ManagerBinaryResolver.gem(forQualifier: mp.package.qualifier)
            var cmd = "\(shellArgument(gem.binary)) install \(shellArgument(mp.package.name))"
                + " -v \(shellArgument(mp.package.version))"
            if let installDir = gem.installDir {
                cmd += " --install-dir \(shellArgument(installDir))"
            }
            appendCommand(cmd)

        case .agentSkill:
            // Skills have no generic install path — they are copied from a source
            // repository or shared dotfiles. Snapshot metadata carries no source, so
            // the user must restore the skill manually.
            let recordedRoot = mp.package.qualifier
                .map(shellCommentText) ?? "no recorded skills root"
            appendManual(
                "# Manual review required: agent skill \(shellCommentText(mp.package.name)) "
                    + "was recorded at \(recordedRoot), but snapshots do not retain its source; "
                    + "reinstall by copying the skill directory back from your dotfiles or repo."
            )

        case .agentCli:
            // Agent CLIs are installed by external installers the snapshot does not
            // track (brew, npm, pkg, the agent's own installer). Restore via the
            // documented installation path for the specific tool.
            let recordedRoot = mp.package.qualifier
                .map(shellCommentText) ?? "no recorded config root"
            appendManual(
                "# Manual review required: agent CLI \(shellCommentText(mp.package.name)) "
                    + "was recorded at \(recordedRoot), but its installer is not in the snapshot; "
                    + "reinstall using the tool's documented install command."
            )

        case .editorExtension:
            // Editors only accept the full publisher.name.
            guard let editor = ScriptGenerator.editorCommand(for: mp.package.qualifier),
                  mp.package.name.contains("."), !mp.package.name.hasPrefix("-") else {
                appendManual(
                    "# Manual review required: editor extension \(shellCommentText(mp.package.name)) was recorded "
                        + "without its publisher or editor; search for it in the editor's Extensions list."
                )
                return
            }
            appendCommand("\(editor) --install-extension \(shellArgument(mp.package.name))")
        }
    }

    private func sectionHeader(for manager: PackageManager) -> String {
        switch manager {
        case .brew:     return "# === Homebrew Formulae ==="
        case .brewCask: return "# === Homebrew Casks ==="
        case .pip:      return "# === pip ==="
        case .npm:      return "# === npm (global) ==="
        case .pipx:     return "# === pipx ==="
        case .uv:       return "# === uv tools ==="
        case .cargo:    return "# === Cargo (Rust) ==="
        case .gem:      return "# === Ruby Gems ==="
        case .mas:      return "# === Mac App Store ==="
        case .agentSkill: return "# === Agent Skills ==="
        case .agentCli: return "# === Agent CLIs ==="
        case .editorExtension: return "# === Editor Extensions ==="
        }
    }

    private func pipxPackageOrder(_ lhs: MissingPackage, _ rhs: MissingPackage) -> Bool {
        let lhsQualifier = lhs.package.qualifier ?? ""
        let rhsQualifier = rhs.package.qualifier ?? ""
        if lhsQualifier != rhsQualifier { return lhsQualifier < rhsQualifier }
        if lhs.package.name != rhs.package.name {
            return lhs.package.name < rhs.package.name
        }
        return lhs.package.version < rhs.package.version
    }

    private func makeISO8601Formatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }
}

private enum CargoRestoreSource {
    enum GitSelector {
        case branch(String)
        case tag(String)
        case revision(String)
    }

    case cratesIO
    case registry(index: String)
    case git(url: String, selector: GitSelector?)
    case path(String)

    init?(recordedSource: String?) {
        guard let recordedSource, Self.isSafe(recordedSource) else { return nil }

        if recordedSource.hasPrefix("registry+") {
            let index = String(recordedSource.dropFirst("registry+".count))
            guard Self.isValidURL(index) else { return nil }
            self = Self.isCratesIOIndex(index) ? .cratesIO : .registry(index: index)
            return
        }

        // Newer cargo versions record sparse registries without the `registry+` in front.
        if recordedSource.hasPrefix("sparse+") {
            guard Self.isValidURL(recordedSource) else { return nil }
            self = Self.isCratesIOIndex(recordedSource) ? .cratesIO : .registry(index: recordedSource)
            return
        }

        if recordedSource.hasPrefix("git+") {
            let sourceURL = String(recordedSource.dropFirst("git+".count))
            guard var components = URLComponents(string: sourceURL),
                  let scheme = components.scheme, !scheme.isEmpty else {
                return nil
            }

            let queryItems = components.queryItems ?? []
            guard queryItems.count <= 1 else { return nil }
            let querySelector: GitSelector?
            if let item = queryItems.first {
                guard let value = item.value, Self.isSafe(value) else { return nil }
                switch item.name {
                case "branch": querySelector = .branch(value)
                case "tag": querySelector = .tag(value)
                case "rev": querySelector = .revision(value)
                default: return nil
                }
            } else {
                querySelector = nil
            }

            let preciseRevision = components.fragment
            if let preciseRevision, !Self.isSafe(preciseRevision) { return nil }
            components.query = nil
            components.fragment = nil
            guard let gitURL = components.string, Self.isValidURL(gitURL) else { return nil }

            self = .git(
                url: gitURL,
                selector: preciseRevision.map(GitSelector.revision) ?? querySelector
            )
            return
        }

        if recordedSource.hasPrefix("path+") {
            let sourceURL = String(recordedSource.dropFirst("path+".count))
            guard var components = URLComponents(string: sourceURL),
                  components.scheme == "file",
                  components.query == nil else {
                return nil
            }
            components.fragment = nil
            guard let fileURLString = components.string,
                  let fileURL = URL(string: fileURLString),
                  fileURL.isFileURL,
                  fileURL.host == nil || fileURL.host == "",
                  fileURL.path.hasPrefix("/"),
                  Self.isSafe(fileURL.path) else {
                return nil
            }
            self = .path(fileURL.path)
            return
        }

        return nil
    }

    func installCommand(packageName: String, version: String) -> String {
        switch self {
        case .cratesIO:
            return "cargo install \(shellArgument(packageName)) --version \(shellArgument(version))"

        case .registry(let index):
            return "cargo install \(shellArgument(packageName)) --version \(shellArgument(version))"
                + " --index \(shellArgument(index))"

        case .git(let url, let selector):
            var command = "cargo install --git \(shellArgument(url))"
            if let selector {
                switch selector {
                case .branch(let branch):
                    command += " --branch \(shellArgument(branch))"
                case .tag(let tag):
                    command += " --tag \(shellArgument(tag))"
                case .revision(let revision):
                    command += " --rev \(shellArgument(revision))"
                }
            }
            return command + " \(shellArgument(packageName))"

        case .path(let path):
            return "cargo install --path \(shellArgument(path))"
        }
    }

    private static func isCratesIOIndex(_ index: String) -> Bool {
        let normalized = index.hasSuffix("/") ? String(index.dropLast()) : index
        return normalized == "https://github.com/rust-lang/crates.io-index"
            || normalized == "https://index.crates.io"
            || normalized == "sparse+https://index.crates.io"
    }

    private static func isValidURL(_ value: String) -> Bool {
        guard isSafe(value) else { return false }
        let transportURL = value.hasPrefix("sparse+")
            ? String(value.dropFirst("sparse+".count))
            : value
        guard let components = URLComponents(string: transportURL),
              let scheme = components.scheme, !scheme.isEmpty else {
            return false
        }
        return components.host != nil || scheme == "file"
    }

    private static func isSafe(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let unsafeScalars = CharacterSet.controlCharacters.union(.newlines)
        return value.unicodeScalars.allSatisfy { !unsafeScalars.contains($0) }
    }
}
