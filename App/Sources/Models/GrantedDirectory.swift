import InstalloryCore
import Foundation

struct GrantedDirectory: Identifiable, Sendable {
    var id: String { path }
    let path: String
    let bookmark: Data

    var displayPath: String {
        path.replacingOccurrences(
            of: UserHome.directory.path,
            with: "~"
        )
    }

    var managersUnlocked: String {
        let home = UserHome.directory.path
        // The known tool folder that is, or holds, this one. Whole folder names
        // are compared, so `~/.gemini` isn't taken for `~/.gem`.
        let known = CanonicalDirectory.all(isAppleSilicon: true)
        if let path = GrantedPathResolver.deepestCoveringPath(for: path, among: known.map(\.path)),
           let directory = known.first(where: { $0.path == path }) {
            // "Homebrew, Homebrew Cask" says the same thing twice.
            return directory.managers.filter { $0 != .brewCask }.map(\.displayName).joined(separator: ", ")
        }
        // Only a folder that holds the home folder can show every tool in it.
        if GrantedPathResolver.deepestCoveringPath(for: home, among: [path]) != nil {
            return "Every tool in your home folder"
        }
        return "Projects and tools inside it"
    }
}
