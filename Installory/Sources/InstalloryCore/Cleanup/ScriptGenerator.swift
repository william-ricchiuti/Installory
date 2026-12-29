import Foundation

/// Metadata about the snapshot captured before this cleanup script was generated.
///
/// Pass this to `ScriptGenerator.generate(packages:snapshot:)` so the script
/// header can reference the snapshot the user can restore from if something goes wrong.
public struct SnapshotContext: Sendable {
    public let id: UUID
    public let createdAt: Date

    public init(id: UUID, createdAt: Date) {
        self.id = id
        self.createdAt = createdAt
    }
}

/// The output of `ScriptGenerator.generate(packages:snapshot:)`.
public struct GeneratedScript: Sendable {
    /// Complete shell script text, to read or save as a file. To paste it into Terminal,
    /// use ``pasteableText``.
    public let scriptText: String
    /// Packages omitted because `isReadOnly == true`. Never appear in the script.
    public let skippedReadOnly: [Package]
    /// Packages included in the script as commented-out lines with a warning banner.
    public let warnedDenylisted: [Package]
    /// Trash mode only: where the script puts each item it moves, keyed by the path the
    /// item came from. Pass this script to `ReinstallScriptGenerator.generate(removing:cleanup:)`
    /// so the undo script moves those items back. Values are already shell-quoted.
    let trashDestinations: [String: String]

    /// The script in a form that can be pasted straight into Terminal. Use this for
    /// "Copy"; show and save `scriptText`.
    public var pasteableText: String { shellPasteableText(for: scriptText) }
}

/// How a generated removal script should treat file-backed packages.
///
/// `.uninstall` (the default) emits each manager's real uninstall command. `.trash`
/// is the reversible alternative: for packages that are just files on disk (agent
/// skills and editor extensions), it moves them into a timestamped folder under
/// `~/.Trash` instead of deleting them. Package-manager packages (brew, pip, npm,
/// …) have no "trash" equivalent, so they still use their normal uninstall command.
public enum RemovalStrategy: Sendable, Equatable {
    case uninstall
    case trash

    public var rawValue: String {
        switch self {
        case .uninstall: return "uninstall"
        case .trash: return "trash"
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "uninstall": self = .uninstall
        case "trash": self = .trash
        default: return nil
        }
    }
}

extension Package {
    /// True when a generated cleanup script would contain a runnable command for
    /// this row under at least one `RemovalStrategy`. The app uses the same
    /// predicate for Cleanup Mode selection controls.
    ///
    /// False for read-only rows, Mac App Store apps, uv rows without a safe
    /// target, and agent CLIs — their script output would be comment-only. A real
    /// agent-skill directory is eligible only because trash mode can move it; use
    /// ``isRemovalScriptEligible(strategy:)`` when the strategy is known.
    public var isRemovalScriptEligible: Bool {
        isRemovalScriptEligible(strategy: .uninstall) || isRemovalScriptEligible(strategy: .trash)
    }

    /// True when `ScriptGenerator.generate(packages:strategy:)` would emit a
    /// runnable (non-comment) command for this row with `strategy`. Rows for
    /// which this is false would produce a comment-only script, so the UI should
    /// not offer them for cleanup under that strategy.
    ///
    /// Denylist status is not considered here; denylisted rows are commented out
    /// by the generator and reported through `GeneratedScript.warnedDenylisted`.
    public func isRemovalScriptEligible(strategy: RemovalStrategy) -> Bool {
        guard !isReadOnly, manager != .mas else { return false }
        if strategy == .trash, ScriptGenerator.trashSource(for: self) != nil {
            return true
        }
        // A name that looks like an option is never passed to a command.
        if name.hasPrefix("-") { return false }
        switch manager {
        case .uv:
            return UvToolEnvironmentIdentity.target(from: qualifier) != nil
        case .agentCli:
            return false
        case .agentSkill:
            return isBrokenAgentSkillLink
        case .editorExtension:
            return ScriptGenerator.editorCommand(for: qualifier) != nil
        case .pip:
            return !ScriptGenerator.isProtectedPython(qualifier)
        case .brew, .brewCask, .npm, .pipx, .cargo, .gem, .mas:
            return true
        }
    }
}

/// Turns a selection of packages into a shell script the user can paste into Terminal.
///
/// This is a pure value: it reads `[Package]` and produces a `GeneratedScript` string.
/// It never touches the filesystem, spawns a process, or accesses the database.
public struct ScriptGenerator: Sendable {
    private let denylist: Denylist

    public init(denylist: Denylist = .default) {
        self.denylist = denylist
    }

    /// Generates a shell script that, when run in Terminal, uninstalls the given packages.
    ///
    /// Snapshot policy belongs to the caller. When snapshot metadata is supplied,
    /// the generated header references it for recovery.
    ///
    /// Behaviour:
    /// - Packages with `isReadOnly == true` are excluded and returned in `skippedReadOnly`.
    /// - Denylisted packages are rendered as commented-out lines at the bottom of the script
    ///   and returned in `warnedDenylisted`.
    /// - Within each manager, packages are topologically sorted so dependents are removed
    ///   before their dependencies. Dependency cycles are flagged with a `# WARNING` comment.
    /// Returns the shell command a user would paste into Terminal to remove this single
    /// package, or `nil` when no shell uninstall command exists for it.
    ///
    /// Returns `nil` for:
    /// - packages where `isReadOnly == true` (system packages cannot be removed)
    /// - `.mas` packages (Mac App Store apps have no CLI uninstall)
    ///
    /// This is a pure per-package display API. It performs no denylist filtering,
    /// dependency sorting, or script-header generation. `renderCommand` remains
    /// private and script-oriented; this method owns the nil cases cleanly.
    ///
    /// Agent rows whose removal is review-only (agent CLIs, real skill
    /// directories, unknown editor roots) return their explanatory `#` comment
    /// so the UI can still show why nothing runs; use
    /// `Package.isRemovalScriptEligible(strategy:)` to decide whether to offer
    /// cleanup at all.
    public func removalCommand(for package: Package) -> String? {
        guard !package.isReadOnly, package.manager != .mas else { return nil }
        if package.manager == .uv, UvToolEnvironmentIdentity.target(from: package.qualifier) == nil {
            return nil
        }
        let command = renderCommand(for: package)
        // The script sets this once at the top; a single line has to carry it.
        return package.manager == .brew || package.manager == .brewCask
            ? "HOMEBREW_NO_AUTOREMOVE=1 \(command)" : command
    }

    public func generate(
        packages: [Package],
        snapshot: SnapshotContext? = nil,
        strategy: RemovalStrategy = .uninstall
    ) -> GeneratedScript {
        var skippedReadOnly: [Package] = []
        var warnedDenylisted: [Package] = []
        var active: [Package] = []

        for pkg in packages {
            if pkg.isReadOnly {
                skippedReadOnly.append(pkg)
            } else if denylist.isDenylisted(pkg) {
                warnedDenylisted.append(pkg)
            } else {
                active.append(pkg)
            }
        }

        let trash = TrashPlan(
            root: "\"$HOME/.Trash/installory-\(Int(Date().timeIntervalSince1970))\"",
            packages: strategy == .trash ? active : []
        )
        let script = buildScript(
            active: active,
            denylisted: warnedDenylisted,
            snapshot: snapshot,
            strategy: strategy,
            trash: trash
        )
        return GeneratedScript(
            scriptText: script,
            skippedReadOnly: skippedReadOnly,
            warnedDenylisted: warnedDenylisted,
            trashDestinations: trash.names.mapValues { "\(trash.root)/\(shellArgument($0))" }
        )
    }

    // MARK: - Script assembly

    private func buildScript(
        active: [Package],
        denylisted: [Package],
        snapshot: SnapshotContext?,
        strategy: RemovalStrategy,
        trash: TrashPlan
    ) -> String {
        var header: [String] = []
        appendHeader(to: &header, snapshot: snapshot, strategy: strategy)
        var out: [String] = []
        if (active + denylisted).contains(where: { $0.manager == .brew || $0.manager == .brewCask }) {
            out.append("# Remove only what is listed here. Without this, Homebrew also removes")
            out.append("# other packages it thinks nothing needs any more.")
            out.append("export HOMEBREW_NO_AUTOREMOVE=1")
        }
        if !trash.names.isEmpty {
            out.append("mkdir -p \(trash.root) || failed+=(\"Trash folder\")")
        }
        appendManagerSections(packages: active, strategy: strategy, trash: trash, to: &out)
        if !denylisted.isEmpty {
            appendDenylistSection(packages: denylisted, to: &out)
        }
        return assembleStepScript(header: header, body: out)
    }

    private func appendHeader(to out: inout [String], snapshot: SnapshotContext?, strategy: RemovalStrategy) {
        let fmt = makeISO8601Formatter()
        out.append("#!/usr/bin/env bash")
        out.append("# Generated by Installory on \(fmt.string(from: Date()))")
        out.append("# Review every line before running. You can run this script manually")
        out.append("# in Terminal — Installory does not execute it for you.")

        if strategy == .trash {
            out.append("#")
            out.append("# Trash mode: file-backed packages are moved to ~/.Trash instead of")
            out.append("# being deleted. Package-manager packages still use their normal")
            out.append("# uninstall command.")
        }

        if let snapshot {
            out.append("#")
            out.append("# Snapshot taken before this script was generated:")
            out.append("#   \(snapshot.id.uuidString)  (created \(fmt.string(from: snapshot.createdAt)))")
            out.append("# To restore the original state if something goes wrong, load this")
            out.append("# snapshot in Installory and use \"Restore Missing Packages\".")
        }
    }

    // MARK: - Manager sections

    // Canonical output order. Managers not in this list are appended alphabetically.
    private static let managerOrder: [PackageManager] = [
        .brew, .brewCask, .pip, .npm, .pipx, .uv, .cargo, .gem, .mas, .agentSkill,
        .agentCli, .editorExtension,
    ]

    private func appendManagerSections(
        packages: [Package],
        strategy: RemovalStrategy,
        trash: TrashPlan,
        to out: inout [String]
    ) {
        let handledSet = Set(Self.managerOrder)

        for manager in Self.managerOrder {
            let pkgs = packages.filter { $0.manager == manager }
            guard !pkgs.isEmpty else { continue }
            appendSection(manager: manager, packages: pkgs, strategy: strategy, trash: trash, to: &out)
        }

        // Any enum case omitted from the preferred order remains deterministic.
        let extra = Set(packages.map { $0.manager })
            .subtracting(handledSet)
            .sorted { $0.rawValue < $1.rawValue }
        for manager in extra {
            let pkgs = packages.filter { $0.manager == manager }
            appendSection(manager: manager, packages: pkgs, strategy: strategy, trash: trash, to: &out)
        }
    }

    private func appendSection(
        manager: PackageManager,
        packages: [Package],
        strategy: RemovalStrategy,
        trash: TrashPlan,
        to out: inout [String]
    ) {
        if manager.groupsByQualifier {
            // pip, npm and gem emit one row per qualifier (interpreter, Node install,
            // Ruby install). Each qualifier gets its own sub-section so the reader can
            // see which installation a block of commands targets.
            let byQualifier = Dictionary(grouping: packages) { $0.qualifier ?? "" }
            for qualifier in byQualifier.keys.sorted() {
                let pkgs = byQualifier[qualifier]!
                // Extensions list no dependencies here, and rows saved by older versions
                // can share an id, which the dependency sort would drop.
                let sorted = manager == .editorExtension
                    ? SortResult(
                        sorted: pkgs.sorted {
                            ($0.id, $0.installPath?.path ?? "") < ($1.id, $1.installPath?.path ?? "")
                        },
                        cyclePackages: []
                    )
                    : topologicalSort(pkgs)
                let header = qualifiedSectionHeader(for: manager, qualifier: qualifier)
                out.append("")
                out.append(header)
                appendCommandLines(
                    sorted: sorted.sorted,
                    cyclePackages: sorted.cyclePackages,
                    strategy: strategy,
                    trash: trash,
                    group: shellGroupLabel(fromHeader: header),
                    to: &out
                )
            }
        } else {
            // pipx and uv can contain distinct managed environments whose internal
            // dependencies are not separate inventory rows. Name-keyed dependency
            // sorting would collapse those records, so keep path-qualified order.
            let sorted = manager == .pipx || manager == .uv
                ? SortResult(
                    sorted: packages.sorted(by: pipxPackageOrder),
                    cyclePackages: []
                )
                : topologicalSort(packages)
            let header = sectionHeader(for: manager)
            out.append("")
            out.append(header)
            appendCommandLines(
                sorted: sorted.sorted,
                cyclePackages: sorted.cyclePackages,
                strategy: strategy,
                trash: trash,
                group: shellGroupLabel(fromHeader: header),
                to: &out
            )
        }
    }

    private func appendCommandLines(
        sorted: [Package],
        cyclePackages: [Package],
        strategy: RemovalStrategy,
        trash: TrashPlan,
        group: String,
        to out: inout [String]
    ) {
        // Two rows can come down to one command, such as two leftover version folders of
        // the same editor extension. The second run would only report a false failure.
        var emitted: Set<[String]> = []
        func append(_ pkg: Package) {
            var lines: [String] = []
            appendSinglePackageLines(for: pkg, strategy: strategy, trash: trash, group: group, to: &lines)
            if emitted.insert(lines).inserted { out.append(contentsOf: lines) }
        }
        sorted.forEach(append)
        if !cyclePackages.isEmpty {
            out.append("# WARNING: dependency cycle detected")
            cyclePackages.forEach(append)
        }
    }

    private func appendSinglePackageLines(
        for pkg: Package,
        strategy: RemovalStrategy,
        trash: TrashPlan,
        group: String,
        to out: inout [String]
    ) {
        let label = "\(group): \(pkg.name)"
        let notRemoved = shellNoticeLine("Not removed: \(pkg.name) (\(group)). The script has a note about it.")
        if pkg.manager == .mas {
            out.append(notRemoved)
            out.append("# \(shellCommentText(pkg.name)): mas does not support CLI uninstall; remove the .app manually from /Applications")
            return
        }

        if strategy == .trash, let cmd = trashCommand(for: pkg, trash: trash) {
            out.append(contentsOf: shellStepLines(command: cmd, label: label))
            return
        }

        if pkg.manager == .agentSkill {
            // Skills have no package-manager backup. A broken symlink can be removed
            // safely (it is just a dangling link); a real skill directory or a
            // resolvable symlink is destructive to delete, so it stays commented.
            if pkg.isBrokenAgentSkillLink {
                let linkPath = Self.agentSkillLinkPath(for: pkg)
                let cmd = "rm \(shellArgument(linkPath))"
                out.append(contentsOf: shellStepLines(command: cmd, label: label))
                return
            }
            out.append(notRemoved)
            let bar = "# " + String(repeating: "=", count: 40)
            out.append(bar)
            out.append("# WARNING: agent skills have no package-manager backup. Removing")
            out.append("# this skill deletes its files permanently.")
            out.append(bar)
            out.append("# \(Self.skillDeleteCommand(for: pkg))")
            return
        }

        if pkg.name.hasPrefix("-") {
            out.append(notRemoved)
            out.append("# \(shellCommentText(pkg.name)): this name starts with \"-\", so a command would read it as an option. Not removed; remove it by hand if you're sure.")
            return
        }

        let cmd = renderCommand(for: pkg)
        if cmd.hasPrefix("#") {
            out.append(notRemoved)
            out.append(cmd)
            return
        }
        out.append(contentsOf: shellStepLines(command: cmd, label: label))

        // For casks, list artifact paths the user may want to clean up manually.
        if pkg.manager == .brewCask, let paths = pkg.artifactPaths, !paths.isEmpty {
            out.append("# Files brew may not remove automatically:")
            for path in paths {
                out.append("#   \(shellCommentText(path))")
            }
        }
    }

    /// Reconstructs the on-disk location of an agent skill row from its qualifier
    /// (owning skills root) and name. Broken-symlink rows store no `installPath`
    /// (the link does not resolve), but the link itself always sits directly under
    /// the owning root, so `qualifier/name` is the exact path to remove.
    static func agentSkillLinkPath(for pkg: Package) -> String {
        guard let root = pkg.qualifier, !root.isEmpty else { return pkg.name }
        return URL(fileURLWithPath: root)
            .appendingPathComponent(pkg.name)
            .standardizedFileURL
            .path
    }

    /// The command that would delete a skill folder. Always shown as a comment. The path
    /// is quoted, because someone who uncomments the line for a folder called `pdf tools`
    /// would otherwise delete `pdf`.
    private static func skillDeleteCommand(for pkg: Package) -> String {
        let target = pkg.installPath?.path ?? pkg.artifactPaths?.first ?? agentSkillLinkPath(for: pkg)
        return shellCommentText("rm -rf \(shellArgument(target))")
    }

    /// The reversible `mv` command used in trash mode, or nil for packages that have
    /// no file-backed form. Moves the item into a fresh, timestamped folder under
    /// `~/.Trash` so a same-named item already in the Trash is never clobbered.
    private func trashCommand(for pkg: Package, trash: TrashPlan) -> String? {
        guard let source = Self.trashSource(for: pkg),
              let name = trash.names[source] else { return nil }
        return "mv \(shellArgument(source)) \(trash.root)/\(shellArgument(name))"
    }

    /// The on-disk path trash mode would move for a file-backed row, or nil when
    /// the row has no file-backed form (package-manager rows, agent CLIs).
    static func trashSource(for pkg: Package) -> String? {
        let source: String?
        switch pkg.manager {
        case .agentSkill:
            source = pkg.isBrokenAgentSkillLink
                ? agentSkillLinkPath(for: pkg)
                : (pkg.installPath?.path ?? pkg.artifactPaths?.first)
        case .editorExtension:
            source = pkg.installPath?.path
        default:
            return nil
        }
        guard let source, !source.isEmpty else { return nil }
        return source
    }

    private func appendDenylistSection(packages: [Package], to out: inout [String]) {
        let bar = "# " + String(repeating: "=", count: 60)
        out.append("")
        out.append(bar)
        out.append("# WARNING: the following packages are commonly depended on by other")
        out.append("# software. Installory has commented them out. Uncomment only if you are")
        out.append("# certain you do not need them.")
        out.append(bar)

        for pkg in packages {
            let group = shellGroupLabel(fromHeader: sectionHeader(for: pkg.manager))
            out.append(shellNoticeLine(
                "Not removed: \(pkg.name) (\(group)). Other software often needs it, so its line is commented out."
            ))
            let reasonSuffix = denylist.reason(for: pkg)
                .map { "  # reason: \(shellCommentText($0))" } ?? ""
            if pkg.manager == .mas {
                out.append("# \(shellCommentText(pkg.name)): mas does not support CLI uninstall; remove the .app manually from /Applications\(reasonSuffix)")
            } else {
                // `shellArgument` protects active commands, but this copy is embedded
                // after `#` and therefore must never contain a physical line break.
                let cmd = shellCommentText(renderCommand(for: pkg))
                out.append("# \(cmd)\(reasonSuffix)")
            }
        }
    }

    // MARK: - Command rendering

    private func renderCommand(for pkg: Package) -> String {
        let name = shellArgument(pkg.name)
        switch pkg.manager {
        case .brew:
            // `--formula`, because brew falls back to a cask of the same name (docker) when
            // the formula is gone, for example when the script is run a second time.
            return "\(shellArgument(ManagerBinaryResolver.brew(forInstallPath: pkg.installPath))) uninstall --formula \(name)"
        case .brewCask:
            return "\(shellArgument(ManagerBinaryResolver.brew(forInstallPath: pkg.installPath))) uninstall --cask \(name)"
        case .pip:
            let interpreter = pkg.qualifier ?? "python3"
            if Self.isProtectedPython(pkg.qualifier) {
                let owner = Self.isUvManagedPython(pkg.qualifier) ? "uv's Python" : "Homebrew's Python"
                return "# \(shellCommentText(pkg.name)): \(owner) blocks pip from changing it (PEP 668), so this "
                    + "line is commented out. If you're sure, remove it with: "
                    + shellCommentText("\(shellArgument(interpreter)) -m pip uninstall --break-system-packages \(name)")
            }
            return "\(shellArgument(interpreter)) -m pip uninstall -y \(name)"
        case .npm:
            // Bare `npm` resolves via PATH, which silently targets the wrong Node
            // install when the same package exists under several. See ManagerBinaryResolver.
            return ManagerBinaryResolver.npmGlobalCommand(
                "uninstall",
                target: Self.npmGlobalName(for: pkg),
                qualifier: pkg.qualifier
            )
        case .pipx:
            let environment = PipxEnvironmentIdentity.environmentName(from: pkg.qualifier)
                ?? pkg.name
            let command = "pipx uninstall \(shellArgument(environment))"
            // pipx has moved its folder over the years, so a Mac can have two of them with
            // the same tool in both. Name the one this row came from.
            guard let home = PipxEnvironmentIdentity.home(from: pkg.qualifier) else { return command }
            return "PIPX_HOME=\(shellArgument(home)) \(command)"
        case .uv:
            guard let target = UvToolEnvironmentIdentity.target(from: pkg.qualifier) else {
                let recordedEnvironment = pkg.qualifier.map(shellCommentText)
                    ?? "no recorded environment path"
                return "# Manual review required: cannot safely target uv tool "
                    + "\(shellCommentText(pkg.name)) from \(recordedEnvironment); "
                    + "no uninstall command generated."
            }
            return "UV_TOOL_DIR=\(shellArgument(target.toolsRoot)) uv tool uninstall "
                + shellArgument(target.environmentName)
        case .cargo:
            return "cargo uninstall \(name)"
        case .gem:
            let gem = ManagerBinaryResolver.gem(forQualifier: pkg.qualifier)
            // `-x` answers the "Remove executables?" question that would stop the script.
            // The question about gems that still need this one is left in place.
            let versionTarget = "\(name) -v \(shellArgument(pkg.version)) -x"
            if let installDir = gem.installDir {
                return "\(shellArgument(gem.binary)) uninstall \(versionTarget) --install-dir \(shellArgument(installDir))"
            }
            return "\(shellArgument(gem.binary)) uninstall \(versionTarget)"
        case .mas:
            // mas has no CLI uninstall; caller handles this case before reaching renderCommand
            return "\(pkg.name)  # remove manually from /Applications"
        case .agentSkill:
            // Broken symlink: remove only the dangling link itself.
            if pkg.isBrokenAgentSkillLink {
                return "rm \(shellArgument(Self.agentSkillLinkPath(for: pkg)))"
            }
            // Real directory or resolvable symlink: destructive, no package-manager
            // backup. Emitted as a comment so it never runs without explicit review.
            return "# \(Self.skillDeleteCommand(for: pkg))  # no package-manager backup"
        case .agentCli:
            // Agent CLIs are typically installed by an external installer (brew, npm,
            // pkg) that this row does not track. Emit a review comment, never a command.
            let configRoot = pkg.qualifier.map(shellCommentText) ?? "unknown config root"
            return "# \(shellCommentText(pkg.name)): remove with the installer that placed it "
                + "(config at \(configRoot)); no generated uninstall command"
        case .editorExtension:
            // `code`/`cursor` — uninstall through the editor's own CLI, which is the
            // only safe path (it also removes the extension from enabled state).
            guard let editor = Self.editorCommand(for: pkg.qualifier) else {
                let recordedRoot = pkg.qualifier.map(shellCommentText) ?? "no recorded editor root"
                return "# Manual review required: no editor CLI known for \(recordedRoot); "
                    + "uninstall \(shellCommentText(pkg.name)) from the editor UI"
            }
            return "\(editor) --uninstall-extension \(shellArgument(Self.editorExtensionID(for: pkg)))"
        }
    }

    /// Maps an editor-extension qualifier (an editor extensions root path) to the
    /// editor CLI binary that manages it. Returns nil when no editor is recognized.
    static func editorCommand(for qualifier: String?) -> String? {
        let path = qualifier ?? ""
        if path.contains("/.cursor/") { return "cursor" }
        if path.contains("/.vscode/") { return "code" }
        return nil
    }

    /// The full `publisher.name` an editor's command line asks for.
    ///
    /// Editors refuse the bare name. The folder is always called
    /// `publisher.name-version`, sometimes with a platform at the end, so the publisher
    /// is read from there when `name` doesn't already have it.
    static func editorExtensionID(for pkg: Package) -> String {
        guard let folder = pkg.installPath?.lastPathComponent,
              let version = folder.range(of: "-\(pkg.version)", options: .backwards)
                ?? folder.range(of: #"-[0-9]+\.[0-9]+"#, options: .regularExpression)
        else { return pkg.name }
        let id = String(folder[..<version.lowerBound])
        let matches = id.lowercased() == pkg.name.lowercased()
            || (id.lowercased().hasSuffix("." + pkg.name.lowercased()) && !id.hasPrefix("."))
        return matches ? id : pkg.name
    }

    /// The name npm knows a global package by: its folder under `node_modules`. For a
    /// package installed under another name (`npm i -g ts4@npm:typescript@4`), the name
    /// inside its `package.json` belongs to a different global package.
    static func npmGlobalName(for pkg: Package) -> String {
        guard let root = pkg.qualifier, !root.isEmpty, let path = pkg.installPath?.path,
              path.hasPrefix(root + "/") else { return pkg.name }
        let folder = path.dropFirst(root.count + 1).split(separator: "/", omittingEmptySubsequences: false)
        let isGlobalName = folder.count == 1 || (folder.count == 2 && folder[0].hasPrefix("@"))
        guard isGlobalName, folder.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasPrefix("-") }) else {
            return pkg.name
        }
        return folder.joined(separator: "/")
    }

    /// Homebrew's Python formulae and the Pythons uv downloads are marked
    /// EXTERNALLY-MANAGED (PEP 668), so pip refuses to change them. Recognised by the
    /// interpreter path (Homebrew `opt`/`Cellar`, anything under /opt/homebrew, or
    /// uv's `python` folder).
    static func isProtectedPython(_ interpreter: String?) -> Bool {
        guard let path = interpreter else { return false }
        return path.hasPrefix("/opt/homebrew/")
            || path.contains("/Cellar/python@")
            || path.contains("/opt/python@")
            || isUvManagedPython(path)
    }

    static func isUvManagedPython(_ interpreter: String?) -> Bool {
        interpreter?.contains("/uv/python/") == true
    }

    private func sectionHeader(for manager: PackageManager) -> String {
        switch manager {
        case .brew:    return "# === Homebrew Formulae ==="
        case .brewCask: return "# === Homebrew Casks ==="
        case .pip:     return "# === pip ==="
        case .npm:     return "# === npm (global) ==="
        case .pipx:    return "# === pipx ==="
        case .uv:      return "# === uv tools ==="
        case .cargo:   return "# === Cargo (Rust) ==="
        case .gem:     return "# === Ruby Gems ==="
        case .mas:     return "# === Mac App Store ==="
        case .agentSkill: return "# === Agent Skills ==="
        case .agentCli: return "# === Agent CLIs ==="
        case .editorExtension: return "# === Editor Extensions ==="
        }
    }

    /// Section header for a manager that groups by qualifier. An empty qualifier means
    /// the scanner recorded no installation, so the plain header is used.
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

    // MARK: - Topological sort

    private struct SortResult: Sendable {
        let sorted: [Package]
        let cyclePackages: [Package]
    }

    struct DependencyOrderingDiagnostics: Sendable, Equatable {
        let enqueuedNodeCount: Int
        let dequeuedNodeCount: Int
        let queueComparisonCount: Int
    }

    private struct LexicographicMinHeap {
        private(set) var comparisonCount = 0
        private var elements: [String] = []

        mutating func insert(_ element: String) {
            elements.append(element)
            var child = elements.count - 1

            while child > 0 {
                let parent = (child - 1) / 2
                guard isOrdered(elements[child], before: elements[parent]) else { break }
                elements.swapAt(child, parent)
                child = parent
            }
        }

        mutating func removeMinimum() -> String? {
            guard !elements.isEmpty else { return nil }
            guard elements.count > 1 else { return elements.removeLast() }

            let minimum = elements[0]
            elements[0] = elements.removeLast()
            var parent = 0

            while true {
                let left = 2 * parent + 1
                guard left < elements.count else { break }

                let right = left + 1
                var minimumChild = left
                if right < elements.count,
                   isOrdered(elements[right], before: elements[left]) {
                    minimumChild = right
                }

                guard isOrdered(elements[minimumChild], before: elements[parent]) else { break }
                elements.swapAt(parent, minimumChild)
                parent = minimumChild
            }

            return minimum
        }

        private mutating func isOrdered(_ lhs: String, before rhs: String) -> Bool {
            comparisonCount += 1
            return lhs < rhs
        }
    }

    private func pipxPackageOrder(_ lhs: Package, _ rhs: Package) -> Bool {
        let lhsQualifier = lhs.qualifier ?? ""
        let rhsQualifier = rhs.qualifier ?? ""
        if lhsQualifier != rhsQualifier { return lhsQualifier < rhsQualifier }
        return lhs.id < rhs.id
    }

    /// Kahn's algorithm over the within-group dependency graph.
    ///
    /// Edge A → B means "A depends on B" so A is removed before B in the script.
    /// Nodes with in-degree 0 among the selected set have no selected dependents
    /// and are safe to remove first. Remaining nodes after the traversal form cycles.
    private func topologicalSort(_ packages: [Package]) -> SortResult {
        Self.makeDependencyOrder(packages).result
    }

    /// Internal instrumentation for regression tests. Production and tests both use
    /// `makeDependencyOrder`, so the reported operation shape covers the real path.
    static func dependencyOrderingDiagnostics(
        for packages: [Package]
    ) -> DependencyOrderingDiagnostics {
        makeDependencyOrder(packages).diagnostics
    }

    private static func makeDependencyOrder(
        _ packages: [Package]
    ) -> (result: SortResult, diagnostics: DependencyOrderingDiagnostics) {
        guard packages.count > 1 else {
            return (
                SortResult(sorted: packages, cyclePackages: []),
                DependencyOrderingDiagnostics(
                    enqueuedNodeCount: packages.count,
                    dequeuedNodeCount: packages.count,
                    queueComparisonCount: 0
                )
            )
        }

        // Package names are not unique within a manager scope: RubyGems permits
        // several installed versions at once. Graph nodes therefore use stable
        // package IDs, while dependency names fan out to every selected package
        // with that normalized name.
        let byID = Dictionary(packages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var idsByName: [String: [String]] = [:]
        for package in byID.values {
            let name = PackageIdentity.normalizedName(package.name, manager: package.manager)
            idsByName[name, default: []].append(package.id)
        }
        for key in idsByName.keys { idsByName[key]?.sort() }

        // in-degree: how many selected packages depend on this node.
        var inDegree: [String: Int] = Dictionary(uniqueKeysWithValues: byID.keys.map { ($0, 0) })
        // adj[x] = dependency package IDs of x that are also selected.
        var adjacencySets: [String: Set<String>] = Dictionary(
            uniqueKeysWithValues: byID.keys.map { ($0, Set<String>()) }
        )

        for package in byID.values {
            for dependencyName in package.dependencies {
                let normalized = PackageIdentity.normalizedName(
                    dependencyName,
                    manager: package.manager
                )
                for dependencyID in idsByName[normalized] ?? []
                    where dependencyID != package.id {
                    if adjacencySets[package.id, default: []].insert(dependencyID).inserted {
                        inDegree[dependencyID, default: 0] += 1
                    }
                }
            }
        }
        let adjacency = adjacencySets.mapValues { $0.sorted() }

        var queue = LexicographicMinHeap()
        var enqueuedNodeCount = 0
        for packageID in inDegree.lazy.filter({ $0.value == 0 }).map(\.key) {
            queue.insert(packageID)
            enqueuedNodeCount += 1
        }

        var result: [Package] = []
        var seen: Set<String> = []
        var dequeuedNodeCount = 0

        while let packageID = queue.removeMinimum() {
            dequeuedNodeCount += 1
            guard !seen.contains(packageID), let package = byID[packageID] else { continue }
            seen.insert(packageID)
            result.append(package)

            for dependencyID in adjacency[packageID, default: []] {
                inDegree[dependencyID, default: 0] -= 1
                if inDegree[dependencyID] == 0 {
                    queue.insert(dependencyID)
                    enqueuedNodeCount += 1
                }
            }
        }

        let cyclePackages = byID.values
            .filter { !seen.contains($0.id) }
            .sorted { $0.id < $1.id }
        return (
            SortResult(sorted: result, cyclePackages: cyclePackages),
            DependencyOrderingDiagnostics(
                enqueuedNodeCount: enqueuedNodeCount,
                dequeuedNodeCount: dequeuedNodeCount,
                queueComparisonCount: queue.comparisonCount
            )
        )
    }

    // MARK: - Utilities

    private func makeISO8601Formatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }
}

enum PipxEnvironmentIdentity {
    enum ReinstallTarget: Equatable {
        case base
        case suffixed(String)
        case manualReview
    }

    static func environmentName(from qualifier: String?) -> String? {
        guard let qualifier, qualifier.hasPrefix("/") else { return nil }
        let rawComponents = qualifier.split(separator: "/", omittingEmptySubsequences: true)
        guard !rawComponents.isEmpty,
              !rawComponents.contains(where: { $0 == "." || $0 == ".." }) else {
            return nil
        }

        let environmentName = URL(fileURLWithPath: qualifier)
            .standardizedFileURL
            .lastPathComponent
        return environmentName.isEmpty ? nil : environmentName
    }

    /// The pipx home an environment sits in: `<home>/venvs/<environment>`.
    static func home(from qualifier: String?) -> String? {
        guard let qualifier, environmentName(from: qualifier) != nil else { return nil }
        let venvs = URL(fileURLWithPath: qualifier).standardizedFileURL.deletingLastPathComponent()
        guard venvs.lastPathComponent == "venvs" else { return nil }
        let home = venvs.deletingLastPathComponent().path
        return home == "/" ? nil : home
    }

    static func reinstallTarget(
        distributionName: String,
        qualifier: String?
    ) -> ReinstallTarget {
        guard isSafeIdentityComponent(distributionName),
              let environmentName = environmentName(from: qualifier),
              isSafeIdentityComponent(environmentName) else {
            return .manualReview
        }
        if environmentName == distributionName { return .base }
        // pipx names the folder after the normalised name: `pre_commit` lives in
        // `pre-commit`, `PyInstaller` in `pyinstaller`.
        let normalizedName = PackageIdentity.normalizedName(distributionName, manager: .pipx)
        if environmentName == normalizedName { return .base }
        for base in [distributionName, normalizedName] where environmentName.hasPrefix(base) {
            return .suffixed(String(environmentName.dropFirst(base.count)))
        }
        return .manualReview
    }

    private static func isSafeIdentityComponent(_ value: String) -> Bool {
        guard !value.isEmpty, !value.contains("/") else { return false }
        let unsafeScalars = CharacterSet.controlCharacters.union(.newlines)
        return value.unicodeScalars.allSatisfy { !unsafeScalars.contains($0) }
    }
}

/// Where trash mode moves file-backed items: one quoted, timestamped folder
/// under `~/.Trash`, and for each item a name taken from its own folder's
/// basename (never from package metadata, which could contain `../`), made
/// unique within the script.
struct TrashPlan {
    /// Already shell-quoted, for example `"$HOME/.Trash/installory-1710000000"`.
    let root: String
    /// Destination name per source path. Not per package id: rows saved by older
    /// versions can share an id while pointing at different folders.
    let names: [String: String]

    init(root: String, packages: [Package]) {
        self.root = root
        var used: Set<String> = []
        var names: [String: String] = [:]
        for package in packages {
            guard let source = ScriptGenerator.trashSource(for: package), names[source] == nil else { continue }
            let base = Self.safeName(URL(fileURLWithPath: source).lastPathComponent)
            var candidate = base
            var counter = 2
            // Lowercased, because macOS disks usually treat `Foo` and `foo` as one name.
            while used.contains(candidate.lowercased()) {
                candidate = "\(base)-\(counter)"
                counter += 1
            }
            used.insert(candidate.lowercased())
            names[source] = candidate
        }
        self.names = names
    }

    /// No path separators, no `.`/`..`, no control characters.
    static func safeName(_ raw: String) -> String {
        let cleaned = shellCommentText(raw)
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return "item" }
        return cleaned
    }
}
