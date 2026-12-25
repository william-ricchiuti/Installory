import Foundation

/// Folders inside the home folder that hold personal data rather than code.
///
/// Onboarding promises Installory doesn't open Documents, Photos, Mail and
/// similar folders. When the granted folder *is* the home folder, the scanners
/// that look for projects and project virtual environments skip these
/// children entirely: no listing, no metadata, no sizing. A folder the user
/// grants on purpose (for example `~/Documents`) is still scanned, because
/// then it's the granted root, not a child of home.
enum PersonalFolders {
    /// Direct children of the home folder that are never inspected.
    static let names: Set<String> = [
        "Documents", "Desktop", "Downloads", "Pictures", "Movies", "Music",
        "Library", "Public", "Applications", ".Trash",
        ".mozilla", ".thunderbird",
        "Dropbox", "Google Drive", "Box", "Box Sync",
    ]

    /// Folders that hold keys, passwords or sign-ins, wherever they are.
    static let secretNames: Set<String> = [
        ".ssh", ".gnupg", ".password-store", ".aws", ".azure", ".gcloud",
        ".kube", ".docker", ".1password", ".op", ".secrets", ".keychain",
    ]

    /// Cloud folders macOS or the sync app names after an account or a date,
    /// such as "OneDrive - Contoso" or "iCloud Drive (Archive)".
    static let namePrefixes = ["onedrive", "icloud drive", "dropbox (", "google drive"]

    private static let loweredNames = Set(names.map { $0.lowercased() })

    /// Library bundles that may sit anywhere directly under home.
    static let bundleSuffixes = [".photoslibrary", ".photolibrary", ".musiclibrary", ".tvlibrary"]

    /// True when `child` is a personal folder directly inside the home folder.
    static func isPersonal(_ child: URL, home: URL) -> Bool {
        let standardized = child.standardizedFileURL
        guard standardized.deletingLastPathComponent().standardizedFileURL.path == home.standardizedFileURL.path else {
            return false
        }
        return isPersonalName(standardized.lastPathComponent)
    }

    /// True when a folder called `name` directly inside the home folder is
    /// personal. Use this when the caller already knows the parent is home.
    static func isPersonalName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return loweredNames.contains(lowered)
            || secretNames.contains(lowered)
            || namePrefixes.contains { lowered.hasPrefix($0) }
            || bundleSuffixes.contains { lowered.hasSuffix($0) }
    }

    /// True for a folder that holds keys, passwords or sign-ins.
    static func isSecretStore(_ url: URL) -> Bool {
        secretNames.contains(url.lastPathComponent.lowercased())
    }

    /// Roots whose contents are never projects: Homebrew's own folders, which
    /// are a Git checkout and would otherwise show up as one.
    static func isToolPrefix(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return ["/opt/homebrew", "/usr/local", "/usr/local/Homebrew", "/home/linuxbrew/.linuxbrew"].contains(path)
    }
}
