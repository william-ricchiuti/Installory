import Foundation

/// Makes text read from files (server names, hook commands, rules, package
/// names and versions) safe to show and to copy into a prompt.
///
/// Anyone who writes a project chooses this text, so it must never be able to
/// start its own line, hide characters, or run on for pages.
enum UntrustedText {
    /// Longest name, version or similar short value.
    static let nameLimit = 120
    /// Longest command, rule or path.
    static let commandLimit = 300

    /// `value` on a single line: line breaks, control characters and
    /// characters that are invisible or change reading direction are removed,
    /// runs of spaces are collapsed where something was removed, and the
    /// result is cut to `limit` characters.
    static func singleLine(_ value: String, limit: Int = .max) -> String {
        var text = value
        if value.unicodeScalars.contains(where: isUnsafe) {
            var cleaned = String.UnicodeScalarView()
            for scalar in value.unicodeScalars {
                if !isUnsafe(scalar) {
                    cleaned.append(scalar)
                } else if !isInvisible(scalar), cleaned.last != " " {
                    cleaned.append(" ")
                }
            }
            text = String(cleaned).trimmingCharacters(in: .whitespaces)
        }
        guard text.count > limit else { return text }
        return String(text.prefix(max(0, limit - 1))) + "…"
    }

    /// A short value for the middle of a sentence. Plain identifiers and paths
    /// stay as they are; anything else is put in quotation marks so it reads
    /// as a name, not as part of the message.
    static func inline(_ value: String, limit: Int = nameLimit) -> String {
        let text = singleLine(value, limit: limit)
        guard !text.isEmpty, !text.unicodeScalars.allSatisfy(isPlain) else { return text }
        return "“" + text.filter { !"“”\"".contains($0) } + "”"
    }

    /// True when `value` can be written into a suggested command unquoted.
    static func isPlainName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= nameLimit && !value.hasPrefix("-")
            && value.unicodeScalars.allSatisfy(isPlain)
    }

    /// Every line of `text`, cleaned and marked with `> `, so nothing in it
    /// can look like a line of the message around it.
    static func quotedBlock(_ text: String, lineLimit: Int = 1_000, maximumLines: Int = .max) -> String {
        let lines = text.split(omittingEmptySubsequences: false) { $0.isNewline }
        var quoted = lines.prefix(maximumLines).map { line -> String in
            let clean = singleLine(String(line), limit: lineLimit)
            return clean.isEmpty ? ">" : "> " + clean
        }
        if lines.count > maximumLines { quoted.append("> …") }
        return quoted.joined(separator: "\n")
    }

    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "A"..."Z", "a"..."z", "0"..."9", ".", "_", "-", "+", "@", "/", "~", ":", "=": true
        default: false
        }
    }

    private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned:
            true
        default:
            isInvisible(scalar)
        }
    }

    /// Characters that take no space: dropped, not replaced with a space.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.generalCategory == .format { return true }
        switch scalar.value {
        case 0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x3164, 0xFFA0: return true
        default: return false
        }
    }
}
