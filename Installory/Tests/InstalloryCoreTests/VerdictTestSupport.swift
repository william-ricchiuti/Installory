import Foundation
import Testing
@testable import InstalloryCore

// Shared by the verdict suites: sample rows, and one check that a package isn't
// called safe, listed as possibly unused, or offered in Free Up Space.

private let day = Date(timeIntervalSince1970: 1_800_000_000)

func testRow(
    _ manager: PackageManager, _ name: String, _ qualifier: String? = nil, version: String = "1.0.0",
    deps: [String] = [], artifacts: [String]? = nil, size: Int64 = 50_000_000, ageDays: Double = 400
) -> Package {
    Package(
        id: "\(manager.rawValue):\(qualifier ?? ""):\(name)", manager: manager, qualifier: qualifier, name: name,
        version: version,
        installPath: manager == .brew ? URL(fileURLWithPath: "/opt/homebrew/Cellar/\(name)/\(version)") : nil,
        installedAt: day.addingTimeInterval(-ageDays * 86_400), installedAtConfidence: .high, sizeBytes: size,
        isExplicit: true, isReadOnly: false, dependencies: deps, artifactPaths: artifacts, lastSeen: day
    )
}

func testVerdict(_ package: Package, in all: [Package], uses: ProgramsInUse = .none) -> RemovalSafetyVerdict {
    RemovalSafetyAnalysis.verdict(
        for: package, reverseDependencyIndex: ReverseDependencyIndex(packages: all),
        orphanedIDs: Set(all.orphanedPackages(programsInUse: uses).map(\.id)), programsInUse: uses
    )
}

func offeredRows(_ all: [Package], uses: ProgramsInUse = .none, limit: Int = 50) -> [Package] {
    FreeUpSpace.bundle(
        packages: all, now: day, reverseDependencyIndex: ReverseDependencyIndex(packages: all),
        programsInUse: uses, limit: limit
    ).candidates.map(\.package)
}

func offeredNames(_ all: [Package], limit: Int = 50) -> [String] {
    offeredRows(all, limit: limit).map(\.name)
}

func expectNotSafe(
    _ package: Package, in all: [Package], uses: ProgramsInUse = .none, _ safety: RemovalSafety = .caution,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(testVerdict(package, in: all, uses: uses).safety == safety, "\(package.name)", sourceLocation: sourceLocation)
    #expect(!offeredRows(all, uses: uses).contains(package), "\(package.name)", sourceLocation: sourceLocation)
    #expect(
        !all.orphanedPackages(programsInUse: uses).contains { $0.id == package.id },
        "\(package.name)", sourceLocation: sourceLocation
    )
}
