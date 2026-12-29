import Foundation

extension DirectoryAccessProvider {
    /// Returns direct directory contents while preserving the provider's order,
    /// or an empty collection when the location is absent or unreadable.
    ///
    /// Callers remain responsible for filtering, sorting, and cancellation so
    /// their existing scan semantics stay explicit at each traversal site.
    func directoryContentsOrEmpty(at url: URL) -> [URL] {
        (try? contentsOfDirectory(at: url)) ?? []
    }
}

extension PersonalFolderLinkCheck {
    /// True when `target`, with links already followed, is in a personal folder
    /// that the user didn't allow. Such a file may be named, but isn't opened.
    func isLeftAlone(_ target: URL, granted: [URL]) -> Bool {
        guard personalFolder(containing: target) != nil else { return false }
        let path = target.standardizedFileURL.pathComponents
        return !granted.contains {
            personalFolder(containing: $0) != nil && path.starts(with: $0.standardizedFileURL.pathComponents)
        }
    }
}

/// Finds the folders a scanner should read, following a folder that is itself
/// a link. Keeping `~/.claude` or `~/.vscode` in a dotfiles folder, or on
/// another disk, is common.
enum LinkedFolders {
    /// The candidates that are folders, or links to folders, in path order.
    ///
    /// Two candidates that lead to the same folder count once. The real folder
    /// wins over a link to it, so its packages keep the same identity whether or
    /// not a link exists.
    static func existing(
        _ candidates: [URL],
        directoryAccess: any DirectoryAccessProvider
    ) -> [URL] {
        var real: [URL] = []
        var linked: [URL] = []
        for candidate in candidates.map(\.standardizedFileURL) {
            guard directoryAccess.fileExists(at: candidate),
                  let metadata = try? directoryAccess.metadata(at: candidate) else { continue }
            let target = directoryAccess.resolvingSymlinks(at: candidate).standardizedFileURL
            switch metadata.kind {
            case .directory:
                if target.path == candidate.path { real.append(candidate) } else { linked.append(candidate) }
            case .symbolicLink:
                // A link to a folder Installory can't look at stays in the list,
                // so the scan can say that access is missing.
                if let kind = try? directoryAccess.metadata(at: target).kind, kind != .directory { continue }
                linked.append(candidate)
            case .regularFile, .other:
                continue
            }
        }
        var seen: Set<String> = []
        return (real + linked)
            .filter {
                seen.insert(directoryAccess.resolvingSymlinks(at: $0).standardizedFileURL.path).inserted
            }
            .sorted { $0.path < $1.path }
    }

    /// The direct contents of `folder`, listed through its real location but
    /// named by the path the user knows.
    static func contents(
        of folder: URL,
        recordingDenialsIn denials: PermissionDenialRecorder,
        directoryAccess: any DirectoryAccessProvider
    ) throws -> [URL] {
        let target = directoryAccess.resolvingSymlinks(at: folder).standardizedFileURL
        do {
            return try directoryAccess.contentsOfDirectory(at: target).map {
                folder.appendingPathComponent($0.lastPathComponent).standardizedFileURL
            }
        } catch where ScanCoordinator.isPermissionDenied(error) {
            denials.recordDenial()
            return []
        } catch where isMissingItem(error) {
            return []
        }
    }
}
