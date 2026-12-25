import Foundation

/// Distils Installory's dependency, denylist, and eligibility analyses into a
/// single `RemovalSafetyVerdict` for a package.
///
/// This is a pure value transformation: no filesystem access, no process
/// spawning, no database I/O. Every input is computed upstream and injected, so
/// the result is deterministic and trivially testable.
///
/// The verdict is deliberately conservative. "Safe" means only "nothing in
/// Installory's inventory depends on it and a removal command can be produced";
/// it never asserts the package is unused by processes, scripts, or tools
/// outside the inventory.
public enum RemovalSafetyAnalysis {

    /// Why "nothing depends on it" says little about this package, or `nil`
    /// when the package lists are a fair guide. Shared with orphan analysis so
    /// both screens agree.
    static func hiddenUseReason(for package: Package, denylist: Denylist) -> String? {
        if let reason = denylist.cautionReason(for: package) { return reason }
        if package.manager == .pip, let project = projectFolder(ofInterpreter: package.qualifier) {
            return "The project in the folder \u{201C}\(project)\u{201D} uses it"
        }
        // Homebrew only knows what other packages need, never whether someone
        // opens an app. Fonts are the exception: nothing stops working.
        if package.manager == .brewCask, !package.name.hasPrefix("font-") {
            return "This is an app. Only you know if you still use it"
        }
        return nil
    }

    /// The project folder's name when a Python lives in that project's own
    /// environment (`.venv` or `venv`, the two names the scanner looks for).
    private static func projectFolder(ofInterpreter interpreter: String?) -> String? {
        let parts = (interpreter ?? "").split(separator: "/")
        guard let index = parts.lastIndex(where: { $0 == ".venv" || $0 == "venv" }), index > 0,
              index + 2 < parts.count, parts[index + 1] == "bin" else { return nil }
        return String(parts[index - 1])
    }

    /// - Parameters:
    ///   - package: The package to classify.
    ///   - reverseDependencyIndex: Index of dependents over the full inventory.
    ///   - orphanedIDs: Package IDs classified as orphan candidates
    ///     (`[Package].orphanedPackages`). Passed as a set for O(1) membership.
    ///   - denylist: Denylist to consult; defaults to `Denylist.default`.
    ///   - programsInUse: What the user's MCP servers, hooks and AI tools run.
    ///     Defaults to nothing known.
    public static func verdict(
        for package: Package,
        reverseDependencyIndex: ReverseDependencyIndex,
        orphanedIDs: Set<String>,
        denylist: Denylist = .default,
        programsInUse: ProgramsInUse = .none
    ) -> RemovalSafetyVerdict {
        // 1. Read-only packages are managed by the system; never removable.
        if package.isReadOnly {
            return RemovalSafetyVerdict(
                safety: .leaveAlone,
                reasons: ["Installed as read-only — managed outside Installory"]
            )
        }

        // 2. Mac App Store apps have no CLI uninstall path.
        if package.manager == .mas {
            return RemovalSafetyVerdict(
                safety: .leaveAlone,
                reasons: ["Remove from the App Store or drag the app to the Trash"]
            )
        }

        // 3. Denylisted packages are commonly depended on by other software.
        //    Say it comes from the list, not from this Mac's dependency graph,
        //    which may show nothing using it (UX-3).
        if let reason = denylist.reason(for: package) {
            return RemovalSafetyVerdict(
                safety: .leaveAlone,
                reasons: ["On Installory\u{2019}s list of tools many others rely on: \(reason)"]
            )
        }

        // 3b. The user's own AI setup starts it.
        if let use = programsInUse.reason(for: package) {
            return RemovalSafetyVerdict(safety: .caution, reasons: [use])
        }

        // 4. No scripted removal command exists.
        if package.manager == .agentCli {
            return RemovalSafetyVerdict(
                safety: .caution,
                reasons: ["Remove with the installer that originally placed it"]
            )
        }
        if !package.isRemovalScriptEligible {
            return RemovalSafetyVerdict(
                safety: .caution,
                reasons: ["Installory can't generate a removal command for this package"]
            )
        }

        // 5. Something in the inventory depends on it.
        let dependents = reverseDependencyIndex.dependents(of: package)
        if !dependents.isEmpty {
            let names = dependents.prefix(3).map(\.name).joined(separator: ", ")
            let extra = dependents.count > 3 ? " (+\(dependents.count - 3) more)" : ""
            return RemovalSafetyVerdict(
                safety: .caution,
                reasons: ["Depended on by \(names)\(extra)"]
            )
        }

        // 5b. Other managers' packages run on it (a Homebrew runtime such as
        //     node@22, ruby, pyenv, uv or pipx with tools installed inside it).
        let hosted = reverseDependencyIndex.hostedPackages(of: package)
        if !hosted.isEmpty {
            let names = hosted.prefix(3)
                .map { "\($0.name) (\($0.manager.hostedLabel))" }
                .joined(separator: ", ")
            let extra = hosted.count > 3 ? " (+\(hosted.count - 3) more)" : ""
            return RemovalSafetyVerdict(
                safety: .caution,
                reasons: ["Other tools you installed need it: \(names)\(extra)"]
            )
        }

        // 5c. Things whose use never shows up in a package list.
        if let reason = hiddenUseReason(for: package, denylist: denylist) {
            return RemovalSafetyVerdict(safety: .caution, reasons: [reason])
        }

        // 6. Installed implicitly as a dependency rather than deliberately.
        if !package.isExplicit {
            return RemovalSafetyVerdict(
                safety: .caution,
                reasons: ["Installed automatically as a dependency"]
            )
        }

        // 7. Explicit, nothing depends on it, not denylisted → orphan candidate.
        if orphanedIDs.contains(package.id) {
            return RemovalSafetyVerdict(
                safety: .safe,
                reasons: [package.manager.recordsDependents
                    ? "Nothing else Installory found depends on it, but your own scripts or apps might"
                    : "Works on its own, but Installory can\u{2019}t see whether your scripts or apps use it"]
            )
        }

        // 8. Removable but outside orphan analysis (managers that don't publish
        //    dependencies, or agent/editor rows). Tailor the reason by manager.
        switch package.manager {
        case .agentSkill:
            if package.isBrokenAgentSkillLink {
                return RemovalSafetyVerdict(
                    safety: .safe,
                    reasons: ["Just a dangling link — removing it is harmless"]
                )
            }
            return RemovalSafetyVerdict(
                safety: .caution,
                reasons: ["Deletes the skill's files permanently — no package-manager backup"]
            )
        case .agentCli:
            return RemovalSafetyVerdict(
                safety: .caution,
                reasons: ["Remove with the installer that originally placed it"]
            )
        case .editorExtension:
            return RemovalSafetyVerdict(
                safety: .caution,
                reasons: ["Remove through the editor — Installory can't verify usage"]
            )
        default:
            return RemovalSafetyVerdict(
                safety: .caution,
                reasons: ["Installory can't verify whether anything depends on this"]
            )
        }
    }
}

private extension PackageManager {
    /// False for managers that install finished tools side by side, where "no
    /// dependents" is always true and so tells the user nothing.
    var recordsDependents: Bool {
        switch self {
        case .cargo, .pipx, .uv: false
        default: true
        }
    }

    /// Short, plain label used when naming packages hosted by a runtime.
    var hostedLabel: String {
        switch self {
        case .npm: "npm"
        case .gem: "gem"
        case .pip: "Python"
        case .pipx: "pipx"
        case .uv: "uv tool"
        case .cargo: "Cargo"
        case .editorExtension: "extension"
        default: rawValue
        }
    }
}
