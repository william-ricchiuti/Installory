import Foundation

/// Reverse-edge index over the installed package graph.
///
/// For every installed package P, each name listed in `P.dependencies` records
/// P as a dependent of that dependency. `orphanedPackages` uses this index too,
/// so "what depends on this package" stays consistent with orphan analysis.
/// Names are normalized via `PackageIdentity.normalizedName`.
///
/// **Limitations (by design):**
/// - Only same-manager, same-qualifier, in-inventory direct dependencies are
///   tracked, plus the links in `PackageIdentity.dependencyScopes(of:)` and
///   `RuntimeHosting`. Other cross-manager dependencies are invisible.
/// - Managers that do not populate `Package.dependencies` never appear as
///   dependents.
public struct ReverseDependencyIndex: Sendable {

    private struct Key: Hashable {
        let manager: PackageManager
        let qualifier: String?
        let name: String

        init(manager: PackageManager, qualifier: String?, name: String) {
            self.manager = manager
            self.qualifier = qualifier
            self.name = PackageIdentity.normalizedName(name, manager: manager)
        }
    }

    private let dependentsByKey: [Key: [String]]
    private let packagesByID: [String: Package]
    private let hostedByFormulaID: [String: [String]]

    public init(packages: [Package]) {
        var reverseDependents: [Key: [String]] = [:]
        var byID: [String: Package] = [:]

        for pkg in packages {
            byID[pkg.id] = pkg
            for dep in pkg.dependencies {
                for scope in PackageIdentity.dependencyScopes(of: pkg) {
                    let key = Key(manager: scope.manager, qualifier: scope.qualifier, name: dep)
                    reverseDependents[key, default: []].append(pkg.id)
                }
            }
        }

        self.dependentsByKey = reverseDependents
        self.packagesByID = byID
        self.hostedByFormulaID = RuntimeHosting.hostedPackageIDs(in: packages)
    }

    /// The installed packages that directly depend on `package`.
    ///
    /// The result is sorted by manager raw value, then name, for deterministic
    /// output. The input is never mutated.
    public func dependents(of package: Package) -> [Package] {
        dependentIDs(of: package)
            .compactMap { packagesByID[$0] }
            .sorted(by: Self.managerThenName)
    }

    /// Everything in the inventory that needs `package`: packages that depend on
    /// it plus packages from other managers that run on it. Use this for "what
    /// needs this?" lists and counts, so they agree with the removal verdict.
    public func packagesNeeding(_ package: Package) -> [Package] {
        dependentIDs(of: package)
            .union(hostedByFormulaID[package.id] ?? [])
            .compactMap { packagesByID[$0] }
            .sorted(by: Self.managerThenName)
    }

    /// Whether `packagesNeeding(_:)` would return anything.
    func isUsed(_ package: Package) -> Bool {
        !dependentIDs(of: package).isEmpty || hostedByFormulaID[package.id] != nil
    }

    private func dependentIDs(of package: Package) -> Set<String> {
        var ids: Set<String> = []
        for scope in PackageIdentity.lookupScopes(of: package) {
            let key = Key(manager: scope.manager, qualifier: scope.qualifier, name: package.name)
            ids.formUnion(dependentsByKey[key] ?? [])
        }
        return ids
    }

    private static func managerThenName(_ lhs: Package, _ rhs: Package) -> Bool {
        if lhs.manager.rawValue != rhs.manager.rawValue {
            return lhs.manager.rawValue < rhs.manager.rawValue
        }
        let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return lhs.id < rhs.id
    }

    /// Packages from other managers that run on this Homebrew formula (for
    /// example npm globals inside `node@22`, gems inside `ruby`, tools inside
    /// `uv` or `pipx`). Empty for anything that isn't such a runtime.
    public func hostedPackages(of package: Package) -> [Package] {
        (hostedByFormulaID[package.id] ?? [])
            .compactMap { packagesByID[$0] }
            .sorted {
                let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
                if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                return $0.id < $1.id
            }
    }

    /// The installed packages that directly depend on the package with the given
    /// inventory id. Returns an empty array when the id is unknown.
    public func dependents(ofPackageID id: String) -> [Package] {
        guard let package = packagesByID[id] else { return [] }
        return dependents(of: package)
    }
}
