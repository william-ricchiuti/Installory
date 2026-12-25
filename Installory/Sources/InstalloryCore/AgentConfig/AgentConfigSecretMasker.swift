import Foundation

/// Masks secret-looking values before they are stored anywhere.
///
/// Every function here returns only masked material; callers must never keep
/// the raw input. Masking rule: first 4 characters + "…", or "••••" when the
/// value is shorter than 8 characters. Environment-variable references are not
/// secrets and are returned verbatim so beginners can see where a value comes from.
enum AgentConfigSecretMasker {
    static let shortMask = "••••"

    /// Applies the masking rule to a literal value.
    static func mask(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        guard value.count >= 8 else { return shortMask }
        return String(value.prefix(4)) + "…"
    }

    /// True when a key name looks like it holds a credential. Matches whole
    /// name segments (`OPENAI_API_KEY`, `DB_PASS`, `apiKey`, `GH_PAT`), so
    /// settings such as `MAX_THINKING_TOKENS` or `GIT_AUTHOR_NAME` don't match.
    static func isSecretKey(_ key: String) -> Bool {
        SecretRedaction.isSecretKeyName(key)
    }

    /// A `${NAME:-default}` style reference whose default is written in the
    /// file (`:-`, `-`, `:=`, `=`, `:?`, `?`, `:+`, `+`). The default is a
    /// literal value, so the whole thing is not just a reference.
    private static let referenceWithDefaultPattern =
        #"\$\{[A-Za-z_][A-Za-z0-9_]*:?[-=?+]([^}]{0,2000}+)\}"#

    /// Masks only the literal default inside `${NAME:-default}` references,
    /// keeping the variable name readable: `${API_KEY:-••••}`. Returns nil when
    /// the value has no literal default.
    static func maskedReferenceDefaults(_ value: String) -> String? {
        guard SecretRedaction.matches(referenceWithDefaultPattern, value) else { return nil }
        guard let expression = try? NSRegularExpression(pattern: referenceWithDefaultPattern) else { return nil }
        let nsValue = value as NSString
        var result = ""
        var cursor = 0
        var maskedAny = false
        for match in expression.matches(in: value, range: NSRange(location: 0, length: nsValue.length)) {
            let defaultRange = match.range(at: 1)
            let defaultValue = nsValue.substring(with: defaultRange)
            result += nsValue.substring(with: NSRange(location: cursor, length: defaultRange.location - cursor))
            if defaultValue.isEmpty || isReference(defaultValue) {
                result += defaultValue
            } else {
                result += shortMask
                maskedAny = true
            }
            cursor = defaultRange.location + defaultRange.length
        }
        result += nsValue.substring(from: cursor)
        return maskedAny ? result : nil
    }

    /// `${API_KEY:-abc}` holds a credential; `${LOG_LEVEL:-info}` doesn't.
    private static func defaultsHoldSecret(_ value: String) -> Bool {
        redactArgument(value).isSecret
    }

    /// Masks a literal value: the default inside a `${NAME:-default}`
    /// reference, or the whole value otherwise.
    static func maskLiteral(_ value: String) -> String {
        maskedReferenceDefaults(value) ?? mask(value)
    }

    /// True when a value only refers to a variable defined elsewhere, such as
    /// `${GITHUB_TOKEN}`, `$TOKEN`, `${env:TOKEN}`, `${input:token}`,
    /// `{env:TOKEN}` (opencode) or `{file:~/.secret}` (opencode), optionally
    /// with a scheme like `Bearer ${TOKEN}`.
    ///
    /// A value only counts as a reference when nothing meaningful is left once
    /// every reference token is removed: at most one leading auth scheme word
    /// (`Bearer`, `Basic`, `Token`) plus whitespace or separator punctuation.
    /// `hunter2pa$word` or `mypassword${X}` therefore stay literal secrets, and
    /// so does `$ecretPass1`: without braces only an upper-case name counts,
    /// since a password may start with `$`.
    static func isReference(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        // `${NAME:-literal}` carries a literal default, so it isn't only a reference.
        if let masked = maskedReferenceDefaults(trimmed), masked != trimmed { return false }
        guard referencePatterns.contains(where: { matches($0, trimmed) }) else { return false }
        var remainder = trimmed
        for pattern in referencePatterns {
            remainder = replacing(pattern, in: remainder, with: " ")
        }
        remainder = remainder.trimmingCharacters(in: .whitespaces)
        if let scheme = remainder.split(separator: " ", maxSplits: 1).first,
           ["bearer", "basic", "token"].contains(scheme.lowercased()) {
            remainder = String(remainder.dropFirst(scheme.count))
        }
        // Separators such as `${USER}:${PASS}` are fine; anything else left
        // over is literal text that may be (part of) a secret.
        return remainder.allSatisfy { " :/@.,;-_+=&?|\"'".contains($0) }
    }

    /// `${...}` first so `$NAME` doesn't eat the brace form's inside.
    private static let referencePatterns = [
        #"\$\{[^}\s]{1,200}+\}"#,
        #"\$[A-Z_][A-Z0-9_]*(?![A-Za-z0-9_])"#,
        #"\{(?:env|file):[^}\s]{1,500}+\}"#,
    ]

    /// Well-known credential formats that are secret regardless of key name.
    static func looksLikeToken(_ value: String) -> Bool {
        SecretRedaction.looksLikeToken(value)
    }

    /// Masks one key/value pair from an `env` or `headers` table.
    static func maskedPair(key: String, value: String) -> MaskedValue {
        if let masked = maskedReferenceDefaults(value) {
            return MaskedValue(key: key, maskedValue: masked, isLiteralSecret: isSecretKey(key) || defaultsHoldSecret(value))
        }
        if isReference(value) {
            return MaskedValue(key: key, maskedValue: value, isLiteralSecret: false)
        }
        let byName = SecretRedaction.isSecretPair(key: key, value: value)
        // `CONNECTION_STRING=Server=db;Password=…` holds one under a plain name.
        let byValue = looksLikeToken(value) || redactArgument(value).isSecret
        let isSecret = !value.isEmpty && (byName || byValue)
        return MaskedValue(key: key, maskedValue: mask(value), isLiteralSecret: isSecret)
    }

    /// Masks secret-looking command-line arguments.
    ///
    /// Besides `--api-key`/`--token`-style flags, the value after a
    /// credential-carrying flag (`--header`/`-H`, `-u`/`--user`,
    /// `-p`/`--password`) is masked; for headers only the value part of a
    /// secret-looking header (`Authorization: …`, `X-Api-Key: …`) is masked.
    /// `--env=NAME=value` and `NAME=value` are read the same way on the inside,
    /// and every argument that is left goes through the shared free-text rules.
    ///
    /// - Returns: the masked arguments and whether any literal secret was found.
    static func maskArguments(_ args: [String]) -> (args: [String], foundSecret: Bool) {
        var result: [String] = []
        var foundSecret = false
        var previousFlag: String?
        for (index, arg) in args.enumerated() {
            var masked: (value: String, isSecret: Bool)?
            // A credential may start with a dash; another flag isn't one.
            if let flag = previousFlag, !SecretRedaction.looksLikeFlag(arg), !arg.hasPrefix("-") || isSecretFlag(flag) {
                masked = maskCredentialFlagValue(flag: flag, value: arg)
                    ?? (isSecretFlag(flag) ? maskNamedValue(key: flag, value: arg) : nil)
            }
            // `-k <key>`, but not `-k` in front of a path or a plain word.
            if masked == nil, previousFlag == "-k", matches(#"^(?=[^0-9]*[0-9])(?=[^A-Za-z]*[A-Za-z])[A-Za-z0-9_-]{12,}$"#, arg) {
                masked = (mask(arg), true)
            }
            // `config set token <value>`.
            if masked == nil, index >= 2, args[index - 2].lowercased() == "set", isSecretKey(args[index - 1]) {
                masked = maskNamedValue(key: args[index - 1], value: arg)
            }
            // `Authorization:`, `Bearer`, `<key>` split at the spaces.
            if masked == nil, index >= 1, isSplitHeader(args[..<index]), !isReference(arg), SecretRedaction.isLongAndMixed(arg) {
                masked = (mask(arg), true)
            }
            let final = masked ?? maskSingleArgument(arg)
            result.append(final.value)
            foundSecret = foundSecret || final.isSecret
            previousFlag = arg.hasPrefix("-") && !arg.contains("=") && masked == nil ? arg : nil
        }
        return (result, foundSecret)
    }

    /// True when the arguments so far end with a credential header that still
    /// waits for its value, with or without a scheme word.
    private static func isSplitHeader(_ before: ArraySlice<String>) -> Bool {
        let words = before.suffix(2).joined(separator: " ").split(separator: " ").map(String.init)
        guard var name = words.last else { return false }
        if ["bearer", "basic", "token"].contains(name.lowercased()), words.count > 1 { name = words[words.count - 2] }
        return name.count > 1 && name.hasSuffix(":") && isSecretKey(String(name.dropLast()))
    }

    /// The value that belongs to a secret-looking name.
    private static func maskNamedValue(key: String, value: String) -> (value: String, isSecret: Bool) {
        let isSecret = !isReference(value) && SecretRedaction.isSecretPair(key: key, value: value)
        return isSecret ? (maskLiteral(value), true) : maskSingleArgument(value)
    }

    /// - Parameter depth: how many `NAME=` were already taken off the front.
    private static func maskSingleArgument(_ arg: String, depth: Int = 0) -> (value: String, isSecret: Bool) {
        if depth < 4, let equals = arg.firstIndex(of: "="), equals != arg.startIndex {
            let name = String(arg[..<equals])
            let value = String(arg[arg.index(after: equals)...])
            if !value.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || "_-.".contains($0) }) {
                if name.hasPrefix("-"), let masked = maskCredentialFlagValue(flag: name, value: value) {
                    return (name + "=" + masked.value, masked.isSecret)
                }
                let masked = isSecretKey(name) ? maskNamedValue(key: name, value: value) : maskSingleArgument(value, depth: depth + 1)
                return (name + "=" + masked.value, masked.isSecret)
            }
        }
        // `-p<password>` in one piece; `-p8080` and `-print` aren't.
        if arg.hasPrefix("-p"), arg.count >= 8, !matches(#"^-p[0-9.:]+$|^-[a-z-]+$"#, arg), arg.contains(where: \.isNumber) {
            return ("-p" + shortMask, true)
        }
        if let sanitizedURL = sanitizedURLArgument(arg) {
            return (sanitizedURL, redactArgument(arg).isSecret)
        }
        if SecretRedaction.matches("^" + SecretRedaction.tokenPattern, arg) { return (mask(arg), true) }
        if let masked = maskedReferenceDefaults(arg) { return (masked, defaultsHoldSecret(arg)) }
        return redactArgument(arg)
    }

    /// Extracts only the host from a URL string; never keeps path or query.
    static func host(of urlString: String) -> String? {
        guard let components = URLComponents(string: urlString.trimmingCharacters(in: .whitespaces)),
              let host = components.host, !host.isEmpty else { return nil }
        if let port = components.port { return "\(host):\(port)" }
        return host
    }

    /// True when a URL embeds credentials (`user:pass@`, `token@`), a
    /// secret-named query parameter with a literal value, or a well-known
    /// token format.
    static func urlContainsSecret(_ urlString: String) -> Bool {
        redactArgument(urlString.trimmingCharacters(in: .whitespaces)).isSecret
    }

    /// Redacts secrets inside a free-form shell command (used for hooks and
    /// permission rules). Uses the same rules as Install History.
    static func redactCommand(_ command: String, maximumLength: Int = 1_024) -> String {
        var value = SecretRedaction.redact(boundedForProcessing(command, maximumLength: maximumLength), replacement: shortMask)
        if let masked = maskedReferenceDefaults(value) { value = masked }
        if value.count > maximumLength {
            value = String(value.prefix(maximumLength)) + "…"
        }
        return value
    }

    /// True when a command or rule has a credential written in it.
    static func commandContainsSecret(_ command: String) -> Bool {
        let text = boundedForProcessing(command, maximumLength: 1_024)
        return SecretRedaction.redact(text, replacement: shortMask, randomPathParts: false) != text
    }

    // MARK: - Private

    /// Only the start of a very long command is shown, so only that much is
    /// read. Cuts at a space, so no half credential is left at the end.
    private static func boundedForProcessing(_ command: String, maximumLength: Int) -> String {
        let limit = 16_384
        guard maximumLength < limit / 2, command.utf8.count > limit else { return command }
        let start = command.prefix(limit)
        guard let space = start.lastIndex(where: \.isWhitespace) else { return String(start) }
        return String(start[..<space])
    }

    /// Flags whose next argument carries a credential even though the flag
    /// name doesn't say so (curl/http-client style).
    private static let headerFlags: Set<String> = ["--header", "-H"]
    private static let userFlags: Set<String> = ["--user", "-u", "--password", "-p"]

    /// Masks the value of a credential-carrying flag; nil when `flag` isn't one.
    private static func maskCredentialFlagValue(flag: String, value: String) -> (value: String, isSecret: Bool)? {
        if headerFlags.contains(flag) {
            return maskHeaderValue(value)
        }
        guard userFlags.contains(flag) else { return nil }
        if value.isEmpty || isReference(value) { return (value, false) }
        // `-p 8080` / `-p 8080:80/tcp` is far more often a port (mapping) than a password.
        if flag == "-p", matches(#"^[0-9.:\[\]]+(?:/(?:tcp|udp))?$"#, value) { return (value, false) }
        // `user:pass`: keep the user name, mask the password.
        if flag == "-u" || flag == "--user", !value.contains("://"), let colon = value.firstIndex(of: ":") {
            let user = String(value[..<colon])
            let password = String(value[value.index(after: colon)...])
            if password.isEmpty || isReference(password) { return (value, false) }
            // `docker run -u 1000:1000` is uid:gid, not user:password.
            if !user.isEmpty, user.allSatisfy(\.isNumber), password.allSatisfy(\.isNumber) { return (value, false) }
            return (user + ":" + shortMask, true)
        }
        if flag == "-u" || flag == "--user" { return value.contains("://") ? nil : (value, false) }
        return (mask(value), true)
    }

    /// `Name: value` header: masks only the value of secret-looking headers.
    private static func maskHeaderValue(_ header: String) -> (value: String, isSecret: Bool) {
        guard let colon = header.firstIndex(of: ":") else {
            if header.isEmpty || isReference(header) { return (header, false) }
            return (mask(header), true)
        }
        let name = header[..<colon].trimmingCharacters(in: .whitespaces)
        let value = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        let secretName = isSecretKey(name) || ["cookie", "proxy-authorization"].contains(name.lowercased())
        guard !value.isEmpty, !isReference(value), secretName || looksLikeToken(value) else {
            return (header, false)
        }
        return (name + ": " + maskHeaderCredential(value), true)
    }

    /// Keeps a leading auth scheme readable: `Bearer abcdef…` → `Bearer ••••`.
    private static func maskHeaderCredential(_ value: String) -> String {
        let parts = value.split(separator: " ", maxSplits: 1)
        if parts.count == 2, ["bearer", "basic", "token"].contains(parts[0].lowercased()) {
            return parts[0] + " " + shortMask
        }
        return mask(value)
    }

    /// `user:pass@host` without a scheme, but not `npm:name@1.2` or
    /// `image:tag@sha256:…`.
    private static let userInfoPattern =
        #"(^|[\s=])(?!(?:npm|jsr|gh|github|git|file|node|pypi|cargo|gem|docker|oci):)([^\s/@:=]{1,100}:)(?!\$)[^\s/@]{1,200}+@(?=[A-Za-z0-9\[])(?!sha256:)"#

    /// The argument with every known credential shape masked. Long random parts
    /// of a URL path are masked too, but may only be an ID, so they don't count
    /// as a found secret on their own.
    private static func redactArgument(_ arg: String) -> (value: String, isSecret: Bool) {
        let known = replacing(
            userInfoPattern, in: SecretRedaction.redact(arg, replacement: shortMask, randomPathParts: false), with: "$1$2••••@"
        )
        let shown = known.contains("://") ? SecretRedaction.redact(known, replacement: shortMask) : known
        return (shown, known != arg)
    }

    private static func isSecretFlag(_ arg: String) -> Bool {
        guard arg.hasPrefix("-"), !arg.contains("=") else { return false }
        let name = arg.drop(while: { $0 == "-" })
        guard !name.isEmpty else { return false }
        return isSecretKey(String(name))
    }

    /// For arguments that are URLs, drops credentials and query strings.
    private static func sanitizedURLArgument(_ arg: String) -> String? {
        guard arg.contains("://"),
              let components = URLComponents(string: arg),
              let scheme = components.scheme,
              let host = components.host else { return nil }
        // `ssh://git@host` names an account and holds no credential.
        let hasUserInfo = components.password != nil || (components.user != nil && redactArgument(arg).isSecret)
        let hasQuery = !(components.query ?? "").isEmpty
        guard hasUserInfo || hasQuery else { return nil }
        let port = components.port.map { ":\($0)" } ?? ""
        let path = components.path.isEmpty ? "" : "/…"
        return "\(scheme)://\(host)\(port)\(path)" + (hasQuery ? "?…" : "")
    }

    private static func matches(_ pattern: String, _ value: String) -> Bool {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return expression.firstMatch(in: value, range: range) != nil
    }

    private static func replacing(_ pattern: String, in value: String, with template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return value }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return expression.stringByReplacingMatches(in: value, range: range, withTemplate: template)
    }
}
