import Foundation

/// Renders paths under the user's home folder as `~/...` so copied prompts
/// don't reveal the account name.
///
/// The home directory is injected; this type never asks the system for it.
public struct HomePathRedactor: Sendable, Equatable {
    public let homePath: String

    public init(homeDirectory: URL) {
        var path = homeDirectory.standardizedFileURL.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        self.homePath = path
    }

    /// `~` for the home folder itself, `~/rest` for anything beneath it,
    /// otherwise the path unchanged.
    public func display(_ url: URL) -> String {
        display(path: url.path)
    }

    public func display(path: String) -> String {
        guard homePath.count > 1 else { return path }
        // macOS paths ignore case: `/users/me` is the same folder.
        guard let match = path.range(of: homePath, options: [.anchored, .caseInsensitive]) else { return path }
        let rest = path[match.upperBound...]
        return rest.isEmpty || rest.hasPrefix("/") ? "~" + rest : path
    }

    /// Replaces every occurrence of the home path inside free text (for
    /// example a rendered Markdown report). Only whole-path matches are
    /// replaced: `/Users/a` is not touched inside `/Users/ab` or inside
    /// `/Volumes/B/Users/a`. Also covers Claude Code's folder naming
    /// (`-Users-a-code`), which spells the path with dashes.
    public func redact(text: String) -> String {
        guard homePath.count > 1 else { return text }
        let end = #"(?![A-Za-z0-9_-]|\.[A-Za-z0-9])"#
        // Claude Code writes a full path in a rule with two slashes: `Read(//Users/a/x)`.
        let path = #"(?:(?<![A-Za-z0-9_./~:-])/|(?<![A-Za-z0-9_.~-]))"# + NSRegularExpression.escapedPattern(for: homePath) + end
        let dashed = String(homePath.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        let folder = "(?<![A-Za-z0-9_-])" + NSRegularExpression.escapedPattern(for: dashed) + "(?![A-Za-z0-9_])"
        var value = text
        for pattern in [path, folder] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            let range = NSRange(value.startIndex..., in: value)
            value = regex.stringByReplacingMatches(in: value, range: range, withTemplate: "~")
        }
        return value
    }
}
