import Foundation

/// One word of a shell command after quote removal.
struct ShellToken: Sendable, Equatable {
    var text: String
    /// True when part of the word comes from a variable or substitution, so
    /// `text` isn't the whole value.
    var isDynamic: Bool

    /// Rebuilds readable command text from words. Values that aren't known are
    /// shown as `…`, and sign-in details in web addresses are left out.
    static func commandText(_ tokens: [ShellToken]) -> String {
        tokens.map { token in
            if token.isDynamic { return "…" }
            let text = maskingSignIn(in: token.text)
            let needsQuotes = text.isEmpty || text.contains { $0.isWhitespace || "\"'\\$`;&|<>()*?#".contains($0) }
            guard needsQuotes else { return text }
            return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        .joined(separator: " ")
    }

    /// Hides the `user:password@` part of a web address. An `@` further on, as
    /// in `git+https://github.com/owner/tool.git@v1.2`, names a version and stays,
    /// unless what comes before it can't be a host name: then it may be a
    /// password that holds a slash.
    private static func maskingSignIn(in text: String) -> String {
        guard let scheme = text.range(of: "://"), let lastAt = text.lastIndex(of: "@"),
              lastAt > scheme.upperBound else { return text }
        let rest = text[scheme.upperBound...]
        let authority = rest.prefix { !"/?#".contains($0) }
        let hostStart = authority.lastIndex(of: "@").map(authority.index(after:)) ?? authority.startIndex
        var signIn = rest[..<lastAt]
        if isHostName(authority[hostStart...]) {
            guard hostStart > authority.startIndex else { return text }
            signIn = authority[..<authority.index(before: hostStart)]
        }
        guard signIn != "git" else { return text }
        return text.replacingCharacters(in: signIn.startIndex..<signIn.endIndex, with: "[REDACTED]")
    }

    /// `github.com` or `pypi.example.com:8443`.
    private static func isHostName(_ text: Substring) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let host = parts.first, host.contains(".") else { return false }
        return host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
            && (parts.count == 1 || (!parts[1].isEmpty && parts[1].allSatisfy(\.isNumber)))
    }
}

/// Splits a command line into its simple commands without running or expanding
/// anything. Redirections, comments and heredoc bodies are dropped.
///
/// Returns nil when the text can't be read safely (an unclosed quote, a
/// function definition, an array), so callers report nothing instead of guessing.
struct ShellCommandSplitter {
    static func split(_ command: String) -> [[ShellToken]]? {
        var splitter = ShellCommandSplitter(characters: Array(command))
        return splitter.run()
    }

    private let characters: [Character]
    private var index = 0
    private var invocations: [[ShellToken]] = []
    private var invocation: [ShellToken] = []
    private var token = ShellToken(text: "", isDynamic: false)
    private var tokenStarted = false
    private var skipsNextToken = false
    private var groupDepth = 0
    private var heredocs: [Heredoc] = []

    private struct Heredoc {
        let delimiter: String
        let stripsTabs: Bool
    }

    private init(characters: [Character]) {
        self.characters = characters
    }

    private func peek(_ offset: Int = 1) -> Character? {
        index + offset < characters.count ? characters[index + offset] : nil
    }

    private mutating func finishToken() {
        guard tokenStarted else { return }
        if skipsNextToken {
            skipsNextToken = false
        } else if !token.text.isEmpty || token.isDynamic {
            invocation.append(token)
        }
        token = ShellToken(text: "", isDynamic: false)
        tokenStarted = false
    }

    private mutating func finishInvocation() {
        finishToken()
        skipsNextToken = false
        if !invocation.isEmpty { invocations.append(invocation) }
        invocation.removeAll(keepingCapacity: true)
    }

    private mutating func run() -> [[ShellToken]]? {
        while index < characters.count {
            let character = characters[index]
            switch character {
            case "'":
                tokenStarted = true
                index += 1
                while index < characters.count, characters[index] != "'" {
                    token.text.append(characters[index])
                    index += 1
                }
                guard index < characters.count else { return nil }
                index += 1
            case "\"":
                guard readDoubleQuotes() else { return nil }
            case "\\":
                if let next = peek() {
                    if next != "\n", next != "\r\n" {
                        token.text.append(next)
                        tokenStarted = true
                    }
                    index += 2
                } else {
                    index += 1
                }
            case "$", "`":
                guard skipSubstitution() else { return nil }
                token.isDynamic = true
                tokenStarted = true
            case "(":
                // Only a plain `( … )` group is a list of commands.
                guard !tokenStarted, invocation.allSatisfy({ ["then", "do", "else", "if", "!"].contains($0.text) }),
                      !skipsNextToken else { return nil }
                finishInvocation()
                groupDepth += 1
                index += 1
            case ")":
                guard groupDepth > 0 else { return nil }
                finishInvocation()
                groupDepth -= 1
                index += 1
            case "#" where !tokenStarted:
                while index < characters.count, !characters[index].isNewline { index += 1 }
            case ";", "|":
                finishInvocation()
                index += 1
            case "&":
                if peek() == ">" {
                    finishToken()
                    index += 1
                } else {
                    finishInvocation()
                    index += 1
                }
            case "<", ">":
                guard readRedirection() else { return nil }
            default:
                if character.isNewline {
                    finishInvocation()
                    index += 1
                    skipHeredocBodies()
                } else if character.isWhitespace {
                    finishToken()
                    index += 1
                } else {
                    token.text.append(character)
                    tokenStarted = true
                    index += 1
                }
            }
        }
        finishInvocation()
        guard groupDepth == 0, !invocations.contains(where: { $0.first?.text == "function" }) else { return nil }
        return invocations
    }

    private mutating func readDoubleQuotes() -> Bool {
        tokenStarted = true
        index += 1
        while index < characters.count {
            let character = characters[index]
            if character == "\"" {
                index += 1
                return true
            }
            if character == "\\", let next = peek() {
                if "$`\"\\".contains(next) {
                    token.text.append(next)
                } else if !next.isNewline {
                    token.text.append(character)
                    token.text.append(next)
                }
                index += 2
                continue
            }
            if character == "$" || character == "`" {
                guard skipSubstitution() else { return false }
                token.isDynamic = true
                continue
            }
            token.text.append(character)
            index += 1
        }
        return false
    }

    /// Moves past `$NAME`, `${…}`, `$(…)`, `$'…'` or `` `…` ``.
    private mutating func skipSubstitution() -> Bool {
        if characters[index] == "`" {
            index += 1
            while index < characters.count, characters[index] != "`" {
                index += characters[index] == "\\" ? 2 : 1
            }
            guard index < characters.count else { return false }
            index += 1
            return true
        }
        index += 1
        guard index < characters.count else { return true }
        switch characters[index] {
        case "(":
            return skipParentheses()
        case "{":
            while index < characters.count, characters[index] != "}" { index += 1 }
            guard index < characters.count else { return false }
            index += 1
            return true
        default:
            while index < characters.count,
                  characters[index] == "_" || characters[index].isLetter || characters[index].isNumber {
                index += 1
            }
            return true
        }
    }

    /// Moves past a balanced `( … )`, honouring quotes and heredocs inside it.
    ///
    /// Each level inside quotes is a nested call, so the depth is limited: a log
    /// can hold any text, and thousands of levels would overflow the stack.
    private mutating func skipParentheses(nesting: Int = 0) -> Bool {
        guard nesting < 50 else { return false }
        var depth = 0
        while index < characters.count {
            switch characters[index] {
            case "\\":
                index += 2
                continue
            case "'":
                index += 1
                while index < characters.count, characters[index] != "'" { index += 1 }
            case "\"":
                index += 1
                while index < characters.count, characters[index] != "\"" {
                    if characters[index] == "\\" {
                        index += 2
                    } else if characters[index] == "$", peek() == "(" {
                        index += 1
                        guard skipParentheses(nesting: nesting + 1) else { return false }
                    } else {
                        index += 1
                    }
                }
            case "(":
                depth += 1
            case ")":
                depth -= 1
                if depth == 0 {
                    index += 1
                    return true
                }
            case "<" where peek() == "<" && peek(2) != "<" && depth == 1:
                index += 2
                guard readHeredocDelimiter() else { return false }
                continue
            case let character where character.isNewline:
                index += 1
                skipHeredocBodies()
                continue
            default:
                break
            }
            index += 1
        }
        return false
    }

    /// `> file`, `2>&1`, `< file`, `<<< text` and heredocs. The target is not
    /// an argument of the command.
    private mutating func readRedirection() -> Bool {
        if tokenStarted, !token.isDynamic, !token.text.isEmpty, token.text.allSatisfy(\.isNumber) {
            token.text = ""
        }
        finishToken()
        if characters[index] == "<", peek() == "<", peek(2) != "<" {
            index += 2
            return readHeredocDelimiter()
        }
        while index < characters.count, "<>&|".contains(characters[index]) { index += 1 }
        if index < characters.count, characters[index] == "(" { return false }
        skipsNextToken = true
        return true
    }

    private mutating func readHeredocDelimiter() -> Bool {
        var stripsTabs = false
        if index < characters.count, characters[index] == "-" {
            stripsTabs = true
            index += 1
        }
        while index < characters.count, characters[index] == " " || characters[index] == "\t" { index += 1 }
        var delimiter = ""
        while index < characters.count, !characters[index].isWhitespace, !";&|<>()".contains(characters[index]) {
            if !"'\"\\".contains(characters[index]) { delimiter.append(characters[index]) }
            index += 1
        }
        guard !delimiter.isEmpty else { return false }
        heredocs.append(Heredoc(delimiter: delimiter, stripsTabs: stripsTabs))
        return true
    }

    /// Called at the start of a line: skips the text of every open heredoc.
    private mutating func skipHeredocBodies() {
        for heredoc in heredocs {
            while index < characters.count {
                var line = ""
                while index < characters.count, !characters[index].isNewline {
                    line.append(characters[index])
                    index += 1
                }
                if index < characters.count { index += 1 }
                if heredoc.stripsTabs { line = String(line.drop { $0 == "\t" }) }
                if line == heredoc.delimiter { break }
            }
        }
        heredocs.removeAll()
    }
}
