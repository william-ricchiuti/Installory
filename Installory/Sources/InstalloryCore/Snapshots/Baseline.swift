/// Baseline comparison support.
///
/// A baseline is a snapshot payload captured on another Mac (or at another
/// point in time) and imported as JSON. Comparing the live inventory against a
/// baseline starts with the same change set as snapshot diffing, then pairs up
/// what is left by name: two Macs rarely keep Python, Node or a home folder at
/// the same path, and a tool installed somewhere else is still installed.
///
/// Reading and writing setup files is in `SetupFile.swift`.
import Foundation

public enum Baseline {
    /// The JSON payload shape expected when importing a baseline file.
    /// `SnapshotPayload` is `Codable` with unknown manager keys skipped, so a
    /// baseline captured by a newer version of Installory remains importable.
    public typealias Payload = SnapshotPayload

    /// Computes what changed between an imported baseline and the live
    /// inventory: packages only on this Mac (`added`), packages only in the
    /// baseline (`removed`), and packages present in both at different
    /// versions (`versionChanged`).
    ///
    /// A package counts as present on both sides when the same manager has it
    /// at any location, except for agent skills and editor extensions, where
    /// the folder says which agent or editor it belongs to.
    public static func changes(from baseline: SnapshotPayload, to livePackages: [Package]) -> SnapshotChangeSet {
        let baseline = baseline.addingExtensionPublishers(from: livePackages)
        let exact = snapshotChanges(from: baselineSnapshot(baseline), to: livePackages)

        let liveNames = Set(livePackages.map { NameKey(manager: $0.manager, package: $0) })
        let baselineNames = Set(baseline.managers.flatMap { manager, packages in
            packages.map { NameKey(manager: manager, package: $0) }
        })
        let unmatchedLive = Dictionary(grouping: exact.added) { NameKey(manager: $0.manager, package: $0) }

        var missing: [MissingPackage] = []
        var versionChanged = exact.versionChanged
        var changedIDs = Set(versionChanged.map(\.id))
        for entry in exact.removed {
            let key = NameKey(manager: entry.manager, package: entry.package)
            guard liveNames.contains(key) else {
                missing.append(entry)
                continue
            }
            // Same package at another location: only a different version is news.
            let candidates = unmatchedLive[key] ?? []
            guard let live = candidates.first,
                  !candidates.contains(where: { $0.version == entry.package.version })
            else { continue }
            let change = VersionChange(
                name: live.name,
                manager: live.manager,
                qualifier: live.qualifier,
                oldVersion: entry.package.version,
                newVersion: live.version
            )
            if changedIDs.insert(change.id).inserted { versionChanged.append(change) }
        }

        return SnapshotChangeSet(
            added: exact.added.filter { !baselineNames.contains(NameKey(manager: $0.manager, package: $0)) },
            removed: withoutForeignLocations(missing, livePackages: livePackages),
            versionChanged: versionChanged
        )
    }

    /// Packages present in the baseline but not on this Mac — the recovery
    /// direction for generating a reinstall script.
    public static func missing(from baseline: SnapshotPayload, to livePackages: [Package]) -> [MissingPackage] {
        changes(from: baseline, to: livePackages).removed
    }

    /// Drops locations this Mac doesn't have, so a reinstall script uses the
    /// ordinary `python3`, `npm` and `gem` instead of a path from the other Mac.
    ///
    /// A package the other Mac had in several such places is listed once, at
    /// its newest version: here they would all install to the same place.
    private static func withoutForeignLocations(
        _ missing: [MissingPackage],
        livePackages: [Package]
    ) -> [MissingPackage] {
        let liveLocations = Set(livePackages.map { Location(manager: $0.manager, qualifier: $0.qualifier) })
        var result: [MissingPackage] = []
        var indexByKey: [NameKey: Int] = [:]
        for entry in missing {
            let location = Location(manager: entry.manager, qualifier: entry.package.qualifier)
            // Without its folder a pnpm or Bun package would be put back with npm.
            guard [.pip, .npm, .gem].contains(entry.manager),
                  ManagerBinaryResolver.otherNodeManager(forQualifier: entry.package.qualifier) == nil,
                  entry.package.qualifier != nil,
                  !liveLocations.contains(location)
            else {
                result.append(entry)
                continue
            }
            let generic = MissingPackage(
                manager: entry.manager,
                package: SnapshotPackage(
                    name: entry.package.name,
                    version: entry.package.version,
                    qualifier: nil,
                    isExplicit: entry.package.isExplicit
                )
            )
            let key = NameKey(manager: entry.manager, package: entry.package)
            if let index = indexByKey[key] {
                let kept = result[index].package.version
                if kept.compare(entry.package.version, options: .numeric) == .orderedAscending {
                    result[index] = generic
                }
            } else {
                indexByKey[key] = result.count
                result.append(generic)
            }
        }
        return result
    }

    private struct Location: Hashable {
        let manager: PackageManager
        let qualifier: String?
    }

    /// Identity that holds across Macs.
    private struct NameKey: Hashable {
        let manager: PackageManager
        let name: String
        /// Several versions of one gem can be installed side by side.
        let gemVersion: String?
        /// Which agent or editor a skill or extension belongs to.
        let owner: String?

        init(manager: PackageManager, package: Package) {
            self.init(manager: manager, name: package.name, version: package.version, qualifier: package.qualifier)
        }

        init(manager: PackageManager, package: SnapshotPackage) {
            self.init(manager: manager, name: package.name, version: package.version, qualifier: package.qualifier)
        }

        private init(manager: PackageManager, name: String, version: String, qualifier: String?) {
            self.manager = manager
            self.name = PackageIdentity.normalizedName(name, manager: manager)
            self.gemVersion = manager == .gem ? version : nil
            switch manager {
            case .agentSkill, .editorExtension:
                self.owner = qualifier.map(Baseline.withoutAccountName)
            default:
                self.owner = nil
            }
        }
    }

    /// `/Users/anna/.claude/skills` and `/Users/ben/.claude/skills` are the
    /// same place for two people.
    static func withoutAccountName(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard path.hasPrefix("/"), parts.count > 1, parts[0] == "Users" || parts[0] == "home" else {
            return path
        }
        return "~/" + parts.dropFirst(2).joined(separator: "/")
    }

    /// Builds a baseline `Snapshot` from an imported payload.
    static func baselineSnapshot(_ payload: SnapshotPayload) -> Snapshot {
        Snapshot(id: UUID(), createdAt: Date(), reason: .manual, note: nil, payload: payload)
    }
}
