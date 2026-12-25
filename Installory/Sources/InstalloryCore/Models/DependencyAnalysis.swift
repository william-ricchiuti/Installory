import Foundation

/// Reverse-dependency analysis for the installed package graph.
///
/// **Limitations (by design):**
/// - Only same-manager, same-qualifier, in-inventory direct dependencies are analysed,
///   plus one cross-manager case: Homebrew runtimes that host other managers'
///   packages (see `RuntimeHosting`). Other cross-manager dependencies (e.g. a
///   Cargo binary calling a Homebrew `ffmpeg`) are invisible.
/// - Managers that do not populate `Package.dependencies` (e.g. `mas`, some
///   `cargo` and `gem` installs) will never produce dependents — this is
///   expected behaviour, not a defect.
/// - "Nothing in your inventory depends on it" ≠ "safe to delete". System-wide
///   usage by other processes, shell scripts, or cross-manager tools is not
///   tracked here.
extension [Package] {

    /// Returns explicitly-installed, non-read-only packages that have no
    /// in-inventory dependents within their own package-manager scope.
    ///
    /// A package qualifies as an orphan candidate when **all** of the following
    /// hold:
    /// - `isExplicit == true`
    /// - `isReadOnly == false`
    /// - it is not denylisted (defaults to `Denylist.default`)
    /// - no other package in the **same manager and qualifier** lists its name
    ///   in `dependencies`, and no other manager's package runs on it
    /// - it isn't something whose use never shows in a package list: an app, a
    ///   version manager, a project's own Python package, or a program in
    ///   `programsInUse`
    ///
    /// The result is sorted by manager raw value, then name, for deterministic
    /// output. The input array is never mutated.
    ///
    /// - Parameter denylist: The denylist to apply; defaults to
    ///   `Denylist.default`. Pass a custom `Denylist` in tests or when the
    ///   caller needs to suppress specific packages.
    /// - Parameter programsInUse: What the user's AI tools run. Defaults to
    ///   nothing known.
    /// - Returns: Orphan candidates, sorted manager-then-name.
    public func orphanedPackages(
        denylist: Denylist = .default,
        programsInUse: ProgramsInUse = .none
    ) -> [Package] {
        let index = ReverseDependencyIndex(packages: self)
        return self
            .filter { pkg in
                pkg.manager.participatesInDependencyAnalysis
                    && pkg.isExplicit
                    && !pkg.isReadOnly
                    && !denylist.isDenylisted(pkg)
                    && programsInUse.reason(for: pkg) == nil
                    && RemovalSafetyAnalysis.hiddenUseReason(for: pkg, denylist: denylist) == nil
                    && !index.isUsed(pkg)
            }
            .sorted {
                if $0.manager.rawValue != $1.manager.rawValue {
                    return $0.manager.rawValue < $1.manager.rawValue
                }
                let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
                if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                return $0.id < $1.id
            }
    }

}

/// Shared package-name identity rules used when comparing scanner output with
/// package-manager metadata or install commands.
enum PackageIdentity {
    /// Where a package's dependency names point. Usually its own manager and
    /// qualifier; a Homebrew cask's receipt lists both formula and cask
    /// dependencies by name, so its names are matched against both. A gem can
    /// also use gems from the home gem folder of the same Ruby version, and a
    /// gem in that folder can use gems from any Ruby of that version.
    static func dependencyScopes(of package: Package) -> [(manager: PackageManager, qualifier: String?)] {
        if package.manager == .brewCask {
            return [(.brewCask, package.qualifier), (.brew, nil)]
        }
        if let folder = gemFolder(of: package) {
            return [(.gem, package.qualifier), (.gem, "\(folder.isHome ? "any" : "home")-gems-\(folder.rubyVersion)")]
        }
        return [(package.manager, package.qualifier)]
    }

    /// The scopes under which other packages may have recorded a dependency on
    /// this one. The counterpart of `dependencyScopes(of:)`.
    static func lookupScopes(of package: Package) -> [(manager: PackageManager, qualifier: String?)] {
        var scopes = [(manager: package.manager, qualifier: package.qualifier)]
        if let folder = gemFolder(of: package) {
            scopes.append((.gem, "any-gems-\(folder.rubyVersion)"))
            if folder.isHome { scopes.append((.gem, "home-gems-\(folder.rubyVersion)")) }
        }
        return scopes
    }

    /// Ruby version and kind of a gem's `<root>/<version>/specifications` folder.
    static func gemFolder(of package: Package) -> (rubyVersion: String, isHome: Bool)? {
        guard package.manager == .gem, let qualifier = package.qualifier else { return nil }
        let parts = qualifier.split(separator: "/")
        guard parts.count > 2, parts.last == "specifications" else { return nil }
        let version = String(parts[parts.count - 2])
        guard version.first?.isNumber == true else { return nil }
        let isHome = qualifier.contains("/.gem/ruby/") || qualifier.contains("/.local/share/gem/ruby/")
        return (version, isHome)
    }

    static func normalizedName(_ name: String, manager: PackageManager) -> String {
        switch manager {
        case .pip, .pipx, .uv:
            return pep503Normalized(name)
        default:
            return name.lowercased()
        }
    }

    /// PEP 503: lowercase and collapse each run of `-`, `_`, or `.` to `-`.
    private static func pep503Normalized(_ name: String) -> String {
        var normalized = ""
        var isInSeparatorRun = false

        for character in name.lowercased() {
            if character == "-" || character == "_" || character == "." {
                if !isInSeparatorRun {
                    normalized.append("-")
                    isInSeparatorRun = true
                }
            } else {
                normalized.append(character)
                isInSeparatorRun = false
            }
        }

        return normalized
    }
}
