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
    /// otherwise the path unchanged. macOS paths normally ignore case.
    public func display(_ url: URL) -> String {
        display(path: url.path)
    }

    public func display(path: String) -> String {
        guard homePath.count > 1 else { return path }
        if path.lowercased() == homePath.lowercased() { return "~" }
        if let range = path.range(of: homePath + "/", options: [.anchored, .caseInsensitive]) {
            return redact(text: "~/" + path[range.upperBound...])
        }
        return redact(text: path)
    }

    /// Replaces every occurrence of the home path inside free text (for
    /// example a rendered Markdown report). Only whole-path matches are
    /// replaced: `/Users/a` is not touched inside `/Users/ab`.
    ///
    /// The account name can also appear where `~` would be wrong: a copy of the
    /// home folder on another disk, or Claude Code's `-Users-name-project`
    /// folder names. There the name alone is replaced with `you`.
    public func redact(text: String) -> String {
        guard homePath.count > 1 else { return text }
        let name = (homePath as NSString).lastPathComponent
        guard text.range(of: name, options: .caseInsensitive) != nil else { return text }
        let home = NSRegularExpression.escapedPattern(for: homePath)
        var result = Self.replace(Self.pathStart + home + Self.nameEnd, in: text, with: "~")
        if homePath.hasPrefix("/Users/"), homePath == "/Users/" + name {
            let escapedName = NSRegularExpression.escapedPattern(for: name)
            result = Self.replace("(/Users/)" + escapedName + Self.nameEnd, in: result, with: "$1you")
            result = Self.replace("(-Users-)" + escapedName + #"(?![\p{L}\p{N}_])"#, in: result, with: "$1you")
        }
        return result
    }

    /// The path must start here: not in the middle of a longer path or word.
    /// `file://` is the one longer form where the home path itself follows.
    /// Claude Code writes a full path in a rule with two slashes, `Read(//Users/a/x)`;
    /// the extra slash goes with it.
    private static let pathStart = #"(?:(?<![\p{L}\p{N}_./~:-])/|(?<![\p{L}\p{N}_./~-])|(?<=file://))"#
    /// The name must end here: `tester.` ends a sentence, `tester.old` is
    /// another folder.
    private static let nameEnd = #"(?![\p{L}\p{N}_-]|\.[\p{L}\p{N}])"#

    private static func replace(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
