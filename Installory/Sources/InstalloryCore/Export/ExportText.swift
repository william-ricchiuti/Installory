import Foundation

/// Text rules shared by everything Installory writes for other people or other
/// programs to read.
enum ExportText {
    // MARK: - Addresses

    /// Removes sign-in details from web addresses: `https://user:pass@host` and
    /// `https://token@host` become `https://host`.
    ///
    /// Cargo records the address a crate was installed from, sign-in details
    /// included. `ssh://git@host` is kept, because `git` there is a fixed
    /// account name and the address doesn't work without it.
    static func withoutCredentials(_ text: String) -> String {
        guard text.contains("://"), text.contains("@") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return credentialPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
    }

    // The lookahead leaves `ssh://name@` alone unless a password follows.
    private static let credentialPattern = try! NSRegularExpression(
        pattern: #"([a-z][a-z0-9+.-]*://)(?!(?<=ssh://)[^\s/@:"']+@)[^\s/"'?#]+@"#,
        options: [.caseInsensitive]
    )

    // MARK: - Markdown

    /// Escapes text for a cell or list item in a Markdown document.
    ///
    /// Names come from folders and manifests on disk, so they can hold anything.
    /// Escaping brackets and angle brackets keeps a name from turning into a
    /// link or a picture that a previewer would load from the web.
    static func markdownCell(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\", "|", "`", "[", "]", "<", ">", "*":
                result.unicodeScalars.append("\\")
                result.unicodeScalars.append(scalar)
            case _ where CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.newlines.contains(scalar):
                result.append(" ")
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
