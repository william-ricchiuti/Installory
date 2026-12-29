import Foundation

/// Scans Mac App Store applications by reading app bundles that contain an
/// App Store receipt at `Contents/_MASReceipt/receipt`.
///
/// This intentionally does not invoke the `mas` CLI. In the sandbox, users must
/// grant read access to `/Applications` or `~/Applications` for this scanner to
/// see app bundles.
public struct MasScanner: PackageScanner, Sendable {
    public let manager: PackageManager = .mas

    private let directoryAccess: any DirectoryAccessProvider
    private let homeDirectory: URL
    private let explicitApplicationDirectories: [URL]?

    public init(
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        homeDirectory: URL = UserHome.directory,
        applicationDirectories: [URL]? = nil
    ) {
        self.directoryAccess = directoryAccess
        self.homeDirectory = homeDirectory
        self.explicitApplicationDirectories = applicationDirectories
    }

    public func isAvailable() async -> Bool {
        for directory in applicationDirectories() {
            guard !Task.isCancelled else { return false }
            let isReadable = (try? directoryAccess.contentsOfDirectory(at: directory)) != nil
            guard !Task.isCancelled else { return false }
            if isReadable { return true }
        }
        return false
    }

    public var unavailableReason: String {
        "Applications folder not granted or not found"
    }

    public func scan() async throws -> [Package] {
        try Task.checkCancellation()
        var sizer = BoundedDirectorySizer(directoryAccess: directoryAccess)
        var seen: Set<String> = []
        var packages: [Package] = []

        for directory in applicationDirectories().sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            for package in try await packagesInApplicationsDir(directory, sizer: &sizer) {
                try Task.checkCancellation()
                if seen.insert(package.id).inserted {
                    packages.append(package)
                }
            }
        }
        let sortedPackages = packages.sorted {
            $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name
        }
        try Task.checkCancellation()
        return sortedPackages
    }

    private static let maximumFolders = 1_000

    private func applicationDirectories() -> [URL] {
        if let explicitApplicationDirectories {
            return explicitApplicationDirectories
        }
        return [
            URL(fileURLWithPath: "/Applications"),
            homeDirectory.appendingPathComponent("Applications"),
        ]
    }

    private func packagesInApplicationsDir(
        _ applicationsDir: URL,
        sizer: inout BoundedDirectorySizer
    ) async throws -> [Package] {
        try Task.checkCancellation()
        let entries = (try? directoryAccess.contentsOfDirectory(at: applicationsDir)) ?? []
        try Task.checkCancellation()
        // People sort apps into folders inside Applications, so look one level in.
        var apps = entries.filter { $0.pathExtension == "app" }
        for entry in entries.prefix(Self.maximumFolders)
            where entry.pathExtension.isEmpty && !entry.lastPathComponent.hasPrefix(".") {
            try Task.checkCancellation()
            guard (try? directoryAccess.metadata(at: entry))?.kind == .directory else { continue }
            apps += directoryAccess.directoryContentsOrEmpty(at: entry).filter { $0.pathExtension == "app" }
        }
        var packages: [Package] = []
        for app in apps.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            if let package = try await makePackage(
                appBundle: app,
                applicationsDir: applicationsDir,
                sizer: &sizer
            ) {
                packages.append(package)
            }
        }
        try Task.checkCancellation()
        return packages
    }

    private func makePackage(
        appBundle: URL,
        applicationsDir: URL,
        sizer: inout BoundedDirectorySizer
    ) async throws -> Package? {
        let receipt = appBundle
            .appendingPathComponent("Contents")
            .appendingPathComponent("_MASReceipt")
            .appendingPathComponent("receipt")
        let infoPlist: URL
        let evidence: URL
        if directoryAccess.fileExists(at: receipt) {
            evidence = receipt
            infoPlist = appBundle.appendingPathComponent("Contents/Info.plist")
        } else {
            // An iPhone or iPad app is wrapped: `Pad.app/Wrapper/Pad.app`, with
            // the App Store's record of it next to the inner app.
            let wrapper = appBundle.appendingPathComponent("Wrapper")
            let storeRecord = wrapper.appendingPathComponent("iTunesMetadata.plist")
            guard directoryAccess.fileExists(at: storeRecord),
                  let inner = directoryAccess.directoryContentsOrEmpty(at: wrapper)
                      .filter({ $0.pathExtension == "app" })
                      .min(by: { $0.path < $1.path }) else { return nil }
            evidence = storeRecord
            infoPlist = inner.appendingPathComponent("Info.plist")
        }
        let info = parseInfoPlist(at: infoPlist)

        let fallbackName = appBundle.deletingPathExtension().lastPathComponent
        let name = info.displayName ?? info.name ?? fallbackName
        let identity = info.bundleIdentifier ?? name
        let version = info.shortVersion ?? info.bundleVersion ?? "unknown"
        try Task.checkCancellation()
        let sizeBytes = try await sizer.measure(
            [.tree(appBundle)],
            constrainedTo: applicationsDir
        ).sizeBytes

        return Package(
            id: "mas::\(identity)",
            manager: .mas,
            qualifier: nil,
            name: name,
            version: version,
            installPath: appBundle,
            installedAt: directoryAccess.modificationDate(at: evidence)
                ?? directoryAccess.modificationDate(at: appBundle),
            installedAtConfidence: .low,
            sizeBytes: sizeBytes,
            isExplicit: true,
            isReadOnly: false,
            dependencies: [],
            artifactPaths: [appBundle.path],
            lastSeen: Date()
        )
    }

    private func parseInfoPlist(at url: URL) -> AppBundleInfo {
        guard let data = try? directoryAccess.data(
                  contentsOf: url, maximumBytes: 8 * 1_024 * 1_024, from: .prefix
              ),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any] else {
            return AppBundleInfo()
        }

        return AppBundleInfo(
            bundleIdentifier: dict["CFBundleIdentifier"] as? String,
            displayName: dict["CFBundleDisplayName"] as? String,
            name: dict["CFBundleName"] as? String,
            shortVersion: dict["CFBundleShortVersionString"] as? String,
            bundleVersion: dict["CFBundleVersion"] as? String
        )
    }
}

private struct AppBundleInfo: Sendable {
    var bundleIdentifier: String?
    var displayName: String?
    var name: String?
    var shortVersion: String?
    var bundleVersion: String?
}
