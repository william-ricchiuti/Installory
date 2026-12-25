import Foundation

/// One set of rules for finding credentials in free text, shared by the AI
/// Setup audit (hook commands, allow rules, arguments) and Install History
/// (shell and agent commands). Keeping one core means a shape caught in one
/// place is caught in the other.
///
/// Rules run in order, each replacing only the secret part so the command
/// stays readable (`curl -H "X-Api-Key: ••••" https://api.example.com`).
enum SecretRedaction {
    // MARK: - Key names

    /// Name segments that mark a credential (`OPENAI_API_KEY`, `DB_PASS`,
    /// `apiKey`, `X-Auth-Token`, `GH_PAT`).
    private static let secretSegments: Set<String> = [
        "KEY", "APIKEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "PASS", "PWD",
        "AUTH", "AUTHORIZATION", "CREDENTIAL", "CREDENTIALS", "COOKIE", "PRIVATE",
        "WEBHOOK", "DSN", "PAT", "BEARER", "PASSPHRASE", "JWT",
    ]

    /// Name segments that often hold a credential but are also ordinary words
    /// (`DESKTOP_SESSION=gnome`). Only a long mixed value counts there.
    private static let possibleSecretSegments: Set<String> = [
        "SIG", "SIGNATURE", "SESSION", "SESSIONID", "SID", "SAS",
    ]

    /// Splits a key name into upper-cased segments on `_`, `-`, `.`, spaces
    /// and camelCase boundaries: `xApiKey` → [X, API, KEY].
    static func nameSegments(_ name: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var previousWasLower = false
        for character in name {
            if character == "_" || character == "-" || character == "." || character == " " || character == ":" {
                if !current.isEmpty { segments.append(current.uppercased()) }
                current = ""
                previousWasLower = false
                continue
            }
            if character.isUppercase, previousWasLower, !current.isEmpty {
                segments.append(current.uppercased())
                current = ""
            }
            current.append(character)
            previousWasLower = character.isLowercase || character.isNumber
        }
        if !current.isEmpty { segments.append(current.uppercased()) }
        return segments
    }

    /// True when a key name looks like it holds a credential. Whole segments
    /// only, so `MAX_THINKING_TOKENS`, `GIT_AUTHOR_NAME` and `KEYBOARD_LAYOUT`
    /// don't match; joined forms such as `PGPASS`, `APIKEY` and `ACCESSTOKEN`
    /// do.
    static func isSecretKeyName(_ name: String) -> Bool {
        let segments = nameSegments(name)
        // `--no-auth`, `--no-password` switch something off.
        if segments.first == "NO" { return false }
        return segments.enumerated().contains { index, segment in
            // A public key is meant to be shared.
            if segment == "KEY", index > 0, ["PUBLIC", "PUBLISHABLE"].contains(segments[index - 1]) { return false }
            if secretSegments.contains(segment) { return true }
            for suffix in ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASS", "PWD"] where segment.count > suffix.count {
                if segment.hasSuffix(suffix), !nonSecretJoinedSegments.contains(segment) { return true }
            }
            return false
        }
    }

    /// Joined words that end like a credential but aren't one.
    private static let nonSecretJoinedSegments: Set<String> = [
        "MONKEY", "HOTKEY", "TURNKEY", "BYPASS", "COMPASS", "SURPASS", "OVERPASS", "PASSPASS", "PUBLICKEY",
    ]

    /// Endings that describe a credential instead of holding one
    /// (`KEY_PATH=/a/b.pem`, `AUTH_MODE=oauth`).
    private static let locationEndings: Set<String> = ["PATH", "DIR", "DIRECTORY", "FILE", "SOCK", "SOCKET"]
    private static let settingEndings: Set<String> = [
        "MODE", "TYPE", "METHOD", "PROVIDER", "NAME", "STRATEGY", "SCHEME", "BACKEND", "HELPER", "ALGORITHM",
        "USER", "USERNAME",
    ]
    private static let addressEndings: Set<String> = ["URL", "URI", "ENDPOINT", "HOST"]

    /// True when `key` and `value` together look like a written-out credential.
    ///
    /// - Parameter inShell: the text is a shell command, where a lower-case
    ///   `$token` is a variable too. In settings files only `$TOKEN` counts,
    ///   because `$ecret` may well be a password.
    static func isSecretPair(key: String, value: String, inShell: Bool = false) -> Bool {
        if isHarmlessValue(value, key: key, inShell: inShell) { return false }
        let segments = nameSegments(key)
        guard isSecretKeyName(key) else {
            return segments.contains(where: possibleSecretSegments.contains) && isLongAndMixed(value)
        }
        guard let last = segments.last else { return true }
        let bare = unquoted(value)
        if locationEndings.contains(last), matches(#"^(?:~|\.{1,2}|\$\{?[A-Za-z_]+\}?)?/|\.[a-z0-9]{2,5}$"#, bare) { return false }
        if settingEndings.contains(last), matches(#"^[A-Za-z][A-Za-z_-]{0,24}$"#, bare) { return false }
        if addressEndings.contains(last), !segments.contains("WEBHOOK"), matches(#"(?i)^https?://"#, bare),
           redact(bare, replacement: "••••") == bare { return false }
        return true
    }

    /// 16 or more characters with both letters and digits.
    static func isLongAndMixed(_ value: String) -> Bool {
        value.count >= 16 && value.contains(where: \.isLetter) && value.contains(where: \.isNumber)
    }

    /// `value` without the (possibly escaped) quotes around it.
    private static func unquoted(_ raw: String) -> String {
        for quote in ["\\\"", "\\'", "\"", "'"] where raw.hasPrefix(quote) && raw.hasSuffix(quote) && raw.count >= 2 * quote.count {
            return String(raw.dropFirst(quote.count).dropLast(quote.count))
        }
        return raw
    }

    // MARK: - Token formats

    /// Well-known credential formats that are secret wherever they appear.
    /// A format only starts at the beginning of a word, so `task-manager` isn't
    /// read as `sk-manager`; `\n` and `%3D` before it count as a break.
    static let tokenPattern = #"(?:(?<![A-Za-z0-9])|(?<=\\[nrt])|(?<=%[0-9A-Fa-f]{2}))(?:"# + [
        // OpenAI, Anthropic, OpenRouter and others that use `sk-`.
        #"sk-ant-[A-Za-z0-9_-]{8,}"#,
        #"sk-(?:proj|svcacct|admin|or|lf)-[A-Za-z0-9_-]{16,}"#,
        #"sk-(?=[A-Za-z_-]{0,60}[0-9])[A-Za-z0-9_-]{16,}"#,
        #"gsk_[A-Za-z0-9]{20,}"#,
        #"xai-[A-Za-z0-9]{20,}"#,
        #"tvly-[A-Za-z0-9-]{16,}"#,
        #"fc-[0-9a-f]{20,}"#,
        #"r8_[A-Za-z0-9]{20,}"#,
        #"pplx-[A-Za-z0-9]{20,}"#,
        #"nvapi-[A-Za-z0-9_-]{20,}"#,
        #"hf_[A-Za-z0-9]{30,}"#,
        // Payment and mail.
        #"(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,}"#,
        #"sk_[A-Za-z0-9]{24,}"#,
        #"whsec_[A-Za-z0-9+/=]{16,}"#,
        #"re_[A-Za-z0-9]{6,12}_[A-Za-z0-9]{16,}"#,
        #"SG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}"#,
        #"shp(?:at|ca|pa|ss)_[A-Fa-f0-9]{20,}"#,
        // Code hosts and package registries.
        #"gh[pousr]_[A-Za-z0-9]{16,}"#,
        #"github_pat_[A-Za-z0-9_]{16,}"#,
        #"gl(?:pat|dt|rt|ptt|cbt|ft|oas|soat)-[A-Za-z0-9_-]{16,}(?:\.[A-Za-z0-9_-]{2,}){0,3}"#,
        #"npm_[A-Za-z0-9]{30,}"#,
        #"pypi-[A-Za-z0-9_-]{16,}"#,
        #"rubygems_[a-f0-9]{32,}"#,
        #"dckr_(?:pat|oat)_[A-Za-z0-9_-]{16,}"#,
        // Work tools.
        #"xox[abcdeposr]-[A-Za-z0-9-]{10,}"#,
        #"xapp-[A-Za-z0-9-]{10,}"#,
        #"lin_(?:api|oauth)_[A-Za-z0-9]{16,}"#,
        #"fig[dour]_[A-Za-z0-9_-]{16,}"#,
        #"ntn_[A-Za-z0-9]{20,}"#,
        #"AT[AC]TT3x[A-Za-z0-9_=-]{16,}"#,
        #"gl(?:sa|c)_[A-Za-z0-9_=+/]{20,}"#,
        #"sntry[su]_[A-Za-z0-9_=+/]{20,}"#,
        // Clouds.
        #"A(?:KIA|SIA)[0-9A-Z]{16}"#,
        #"AIza[0-9A-Za-z_-]{30,}"#,
        #"GOCSPX-[A-Za-z0-9_-]{16,}"#,
        #"ya29\.[A-Za-z0-9_-]{16,}"#,
        #"sbp_[a-z0-9]{20,}"#,
        #"sb_secret_[A-Za-z0-9_-]{16,}"#,
        #"do[opr]_v1_[a-f0-9]{20,}"#,
        #"hvs\.[A-Za-z0-9_-]{20,}"#,
        #"tskey-[a-z]{2,10}-[A-Za-z0-9-]{16,}"#,
        #"dp\.(?:pt|st|ct|sa)\.[A-Za-z0-9_.-]{20,}"#,
        #"[A-Za-z0-9]{14}\.atlasv1\.[A-Za-z0-9_-]{40,}"#,
        #"ops_eyJ[A-Za-z0-9_=-]{16,}"#,
        #"AGE-SECRET-KEY-1[A-Z0-9]{40,}"#,
        // Services with an MCP server.
        #"ctx7sk-[A-Za-z0-9-]{16,}"#,
        #"apify_api_[A-Za-z0-9]{20,}"#,
        #"phx_[A-Za-z0-9]{20,}"#,
        #"PMAK-[a-f0-9]{16,}-[a-f0-9]{20,}"#,
        #"pat-(?:na|eu|ap)[0-9]-[a-f0-9]{8}-[a-f0-9-]{20,}"#,
        // JSON web tokens. Bounded and possessive, so many false starts stay cheap.
        #"eyJ[A-Za-z0-9_-]{8,2000}+\.[A-Za-z0-9_-]{8,}+(?:\.[A-Za-z0-9_-]*+){1,3}"#,
    ].joined(separator: "|") + ")"

    /// URLs whose path is the credential.
    static let webhookPattern =
        #"(?i)(https?://(?:hooks\.slack\.com/services/|(?:canary\.|ptb\.)?discord(?:app)?\.com/api/webhooks/|[a-z0-9.-]{1,200}\.webhook\.office\.com/webhookb2/|api\.telegram\.org/(?:file/)?bot|hooks\.zapier\.com/hooks/catch/|mcp\.zapier\.com/api/mcp/s/))[^\s"'<>\\]+"#

    static func looksLikeToken(_ value: String) -> Bool {
        matches(tokenPattern, value) || matches(webhookPattern, value)
    }

    // MARK: - References

    /// `${NAME}`, `${env:NAME}`, `{env:NAME}` and `{file:path}`.
    private static let braceReference = #"\$\{(?:[A-Za-z_][A-Za-z0-9_]*|[a-z]+:[A-Za-z0-9_.-]+)\}|\{(?:env|file):[^}\s]+\}"#

    /// True when the whole value points at a variable defined elsewhere.
    /// `${A}secret` still holds a literal and `${NAME:-default}` a literal
    /// default, so neither counts.
    static func isWholeReference(_ value: String, inShell: Bool) -> Bool {
        let bare = inShell ? #"\$(?:[A-Z_][A-Z0-9_]*|[a-z_]+)"# : #"\$[A-Z_][A-Z0-9_]*"#
        return matches("^(?:\(braceReference)|\(bare))$", value)
    }

    // MARK: - Free text

    /// Words that name an `Authorization` scheme.
    private static let schemeWords: Set<String> = [
        "bearer", "basic", "token", "apikey", "api-key", "bot", "digest", "key", "oauth", "ssws", "negotiate",
        "aws4-hmac-sha256",
    ]

    /// Redacts credentials in a command or message, replacing each secret with
    /// `replacement`.
    ///
    /// - Parameter randomPathParts: also replace long random parts of URL
    ///   paths. They may be a credential or only an ID, so callers that count
    ///   secrets turn this off.
    ///
    /// Every pattern has a fixed look-ahead or can't restart inside what it
    /// has already read, so the time grows in step with the length of the text.
    static func redact(_ text: String, replacement: String, randomPathParts: Bool = true) -> String {
        var value = text
        let r = NSRegularExpression.escapedTemplate(for: replacement)

        // PEM and PGP private keys. Without an END line (a cut-off paste) the
        // rest of the text goes.
        if value.contains("PRIVATE KEY") {
            let privateKeyLabel = replacement == "[REDACTED]" ? "[REDACTED PRIVATE KEY]" : replacement
            value = replacing(
                #"(?s)-----BEGIN (?:[A-Z0-9 ]{1,40} )?PRIVATE KEY(?: BLOCK)?-----.*?(?:-----END (?:[A-Z0-9 ]{1,40} )?PRIVATE KEY(?: BLOCK)?-----|\z)"#,
                in: value, with: NSRegularExpression.escapedTemplate(for: privateKeyLabel)
            )
        }
        // URLs whose path is the secret: keep the host, drop the rest.
        value = replacing(webhookPattern, in: value, with: "$1\(r)")
        value = redactingURLs(in: value, replacement: replacement, randomPathParts: randomPathParts)
        value = redactingHeaders(in: value, replacement: replacement)

        // `Bearer abc` outside a header. `brew install bearer semgrep` is a
        // package list, so the scheme must follow `:`, `=` or a quote, or be
        // followed by something that looks like a credential.
        value = replacing(#"(?i)((?<=[:="'])\s{0,4}(?:Bearer|Basic|token)\s{1,8})[A-Za-z0-9._~+/-]{4,}+={0,2}"#, in: value, with: "$1\(r)")
        value = replacing(#"(\b(?:Bearer|Basic)\s{1,8})(?=[A-Za-z._~+/-]{0,80}[0-9])[A-Za-z0-9._~+/-]{4,}+={0,2}"#, in: value, with: "$1\(r)")
        value = replacing(#"(?i)(\b(?:Bearer|Basic|token)\s{1,8})(?=[A-Za-z._~+/-]{0,80}[0-9])[A-Za-z0-9._~+/-]{20,}+={0,2}"#, in: value, with: "$1\(r)")

        // Commands that take a credential without naming it. Each looks at most
        // 200 characters past the command name.
        for pattern in credentialArgumentPatterns {
            value = redactingValues(after: pattern, in: value, replacement: replacement) { _, _, found in
                !isHarmlessValue(found, key: "password", inShell: true)
                    && !matches(#"^[0-9.:\[\]]+(?:/(?:tcp|udp))?$"#, unquoted(found))
            }
        }
        // `curl -u name:password`: keep the name.
        value = replacing(#"(?i)(\b(?:curl|wget|http|xh)\b[^\n|;&]{0,200}?\s(?:-u|--user|--proxy-user)(?:\s{1,8}|=)(["'])[^:"'\n]{0,100}):(?!\$)[^"'\n]+"#, in: value, with: "$1:\(r)")
        value = replacing(#"(?i)(\b(?:curl|wget|http|xh)\b[^\n|;&]{0,200}?\s(?:-u|--user|--proxy-user)(?:\s{1,8}|=)[^\s:'"]{0,100}):(?!\$[A-Za-z_{]+)[^\s'"]+"#, in: value, with: "$1:\(r)")
        value = replacing(#"(\bcurl\b[^\n|;&]{0,200}?\s(?:-b|--cookie)(?:\s{1,8}|=)(["']))[^"'=\n]{1,100}=[^"'\n]+"#, in: value, with: "$1\(r)")
        value = replacing(#"(\bcurl\b[^\n|;&]{0,200}?\s(?:-b|--cookie)(?:\s{1,8}|=))[^\s"'=]{1,100}=[^\s"']+"#, in: value, with: "$1\(r)")
        // A password piped into a command that reads it.
        value = replacing(
            #"(\b(?:echo|printf)\s{1,8}(?:-n\s{1,8}|["']?%s["']?\s{1,8})?)(?!["']?\$)(?:"[^"\n]{0,400}"|'[^'\n]{0,400}'|[^\s|;&"']{1,400})(?=\s{0,8}\|\s{0,8}(?:sudo\b[^\n|;&]{0,80}?\s(?:-[A-Za-z]{0,6}S\b|--stdin)|[^\n|;&]{1,200}?\s(?:--password-stdin|--with-token)))"#,
            in: value, with: "$1\(r)"
        )

        // Key/value pairs for secret-looking keys, with an optional opening
        // quote before the key (`-H "X-Api-Key: …"`, `{"apiKey": "…"}`) and
        // an optional `--` flag prefix. The key itself is checked by name.
        value = redactingKeyValues(in: value, replacement: replacement)

        // Standalone token formats.
        return replacing(tokenPattern, in: value, with: r)
    }

    /// Text up to the start of a credential, for commands whose flag doesn't
    /// say what it holds. `mysql -p3306` style ports are left alone.
    private static let credentialArgumentPatterns = [
        #"(?i)\b(?:docker|podman|helm|oras|az|oc)\b[^\n|;&]{0,40}?\blogin\b[^\n|;&]{0,200}?\s(?:(?-i:-p)|--password)(?:\s{1,8}|=)"#,
        #"\bsshpass\s{1,8}-p\s{0,8}"#,
        #"\b(?:mysql|mysqldump|mysqladmin|mysqlimport|mysqlsh|mariadb|mariadb-dump)\b[^\n|;&]{0,200}?\s-p(?=[^\s-])"#,
        #"\btwine\b[^\n|;&]{0,200}?\s-p\s{1,8}"#,
        #"\bredis-cli\b[^\n|;&]{0,200}?\s-a\s{1,8}"#,
        #"\bsecurity\s{1,8}add-(?:generic|internet)-password\b[^\n|;&]{0,200}?\s-w\s{1,8}(?!-)"#,
        #"\bsecurity\s{1,8}(?:unlock-keychain|create-keychain|set-key-partition-list)\b[^\n|;&]{0,200}?\s-[pk]\s{1,8}(?!-)"#,
        #"\bvault\s{1,8}login\s{1,8}(?!-)"#,
        #"\bhtpasswd\s{1,8}-[A-Za-z]{0,6}b[A-Za-z]{0,6}\s{1,8}\S{1,200}\s{1,8}\S{1,100}\s{1,8}"#,
        #"\bopenssl\s{1,8}enc\b[^\n|;&]{0,200}?\s-k\s{1,8}"#,
        // A `.netrc` line.
        #"\blogin\s{1,8}\S{1,100}\s{1,8}password\s{1,8}"#,
        #"\bgh\s{1,8}secret\s{1,8}set\b[^\n|;&]{0,200}?\s(?:-b|--body)(?:\s{1,8}|=)"#,
    ]

    /// Replaces masked values that still show their first characters
    /// (`abcd…`, as `AgentConfigSecretMasker.mask` produces) with `••••`, for
    /// text that may be copied into a prompt.
    static func hidingMaskedPrefixes(_ text: String) -> String {
        replacing(#"(^|[\s=:"'])[^\s=:"'…]{1,4}…(?=$|[\s"',;)])"#, in: text, with: "$1••••")
    }

    // MARK: - URLs

    /// Replaces the sign-in part of URLs (`scheme://user:pass@host`) and long
    /// random parts of the path. Passwords may hold an unescaped `/`, `#` or
    /// `@`, which a strict URL parser rejects, so this reads the text itself.
    private static func redactingURLs(in text: String, replacement: String, randomPathParts: Bool) -> String {
        guard text.contains("://"),
              let expression = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9+.-])([A-Za-z][A-Za-z0-9+.-]{0,30}://)([^\s"'<>\\]+)"#)
        else { return text }
        let nsText = text as NSString
        var result = ""
        var cursor = 0
        for match in expression.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            let bodyRange = match.range(at: 2)
            let scheme = nsText.substring(with: match.range(at: 1)).lowercased()
            let body = nsText.substring(with: bodyRange)
            result += nsText.substring(with: NSRange(location: cursor, length: bodyRange.location - cursor))
            result += redactedURLBody(body, scheme: scheme, replacement: replacement, randomPathParts: randomPathParts)
            cursor = bodyRange.location + bodyRange.length
        }
        return result + nsText.substring(from: cursor)
    }

    private static func redactedURLBody(
        _ body: String, scheme: String, replacement: String, randomPathParts: Bool
    ) -> String {
        var prefix = ""
        var rest = Substring(body)
        if let at = signInEnd(in: body) {
            let signIn = String(body[..<at])
            let afterAt = body[body.index(after: at)...]
            let isWeb = scheme.hasSuffix("http://") || scheme.hasSuffix("https://")
            let secret: Bool
            if signIn.contains(replacement) {
                secret = false
            } else if let colon = signIn.firstIndex(of: ":") {
                let password = String(signIn[signIn.index(after: colon)...])
                secret = !password.isEmpty && !isWholeReference(password, inShell: true)
            } else {
                // `git@github.com` and `postgres://me@localhost` only name an
                // account; `https://<token>@host` is a credential.
                secret = isWeb && signIn != "git" && !isWholeReference(signIn, inShell: true)
            }
            prefix = (secret ? replacement : signIn) + "@"
            rest = afterAt
        }
        guard randomPathParts, let slash = rest.firstIndex(of: "/") else { return prefix + rest }
        let end = rest.firstIndex { $0 == "?" || $0 == "#" } ?? rest.endIndex
        guard slash < end else { return prefix + rest }
        let path = rest[slash..<end].split(separator: "/", omittingEmptySubsequences: false)
            .map { isRandomPathPart($0) ? replacement : String($0) }
            .joined(separator: "/")
        return prefix + rest[..<slash] + path + rest[end...]
    }

    /// The `@` that ends the sign-in part, or nil when there is none.
    private static func signInEnd(in body: String) -> String.Index? {
        let isBreak: (Character) -> Bool = { $0 == "/" || $0 == "?" || $0 == "#" }
        let authorityEnd = body.firstIndex(where: isBreak) ?? body.endIndex
        if let at = body[..<authorityEnd].lastIndex(of: "@") { return at }
        // `user:a/b@host`: a colon followed by something that isn't a port.
        guard authorityEnd < body.endIndex, !body.hasPrefix("["),
              let colon = body[..<authorityEnd].firstIndex(of: ":") else { return nil }
        let port = body[body.index(after: colon)..<authorityEnd]
        guard !port.isEmpty, !port.allSatisfy(\.isNumber), !port.hasPrefix("$"),
              let first = body[authorityEnd...].firstIndex(of: "@") else { return nil }
        let next = body[first...].firstIndex(where: isBreak) ?? body.endIndex
        return body[first..<next].lastIndex(of: "@")
    }

    /// 20 or more characters that switch between upper case, lower case and
    /// digits far more often than names do. Commit hashes and UUIDs have no
    /// upper-case letters and stay.
    static func isRandomPathPart(_ part: Substring) -> Bool {
        guard part.utf8.count >= 20 else { return false }
        var counts = [0, 0, 0]
        var switches = 0
        var previous: Int?
        for byte in part.utf8 {
            let kind: Int
            switch byte {
            case 0x30...0x39: kind = 0
            case 0x41...0x5A: kind = 1
            case 0x61...0x7A: kind = 2
            case 0x2D, 0x5F, 0x3D: continue
            default: return false
            }
            counts[kind] += 1
            if let previous, previous != kind { switches += 1 }
            previous = kind
        }
        return !counts.contains(0) && Double(switches) >= 0.38 * Double(part.utf8.count)
    }

    // MARK: - Headers

    /// `Authorization` and `Cookie` hold the credential in the whole value, so
    /// everything up to the closing quote goes. Without a quote, only the
    /// scheme word and the next word are read.
    private static func redactingHeaders(in text: String, replacement: String) -> String {
        guard text.range(of: "authorization", options: .caseInsensitive) != nil
            || text.range(of: "cookie", options: .caseInsensitive) != nil else { return text }
        let name = #"(?:proxy-)?authorization|(?:set-)?cookie"#
        var value = text
        for pattern in [
            #"(?i)("(?:\#(name))\s{0,8}:\s{0,8})((?:[^"\\\r\n]++|\\.)++)"#,
            #"(?i)('(?:\#(name))\s{0,8}:\s{0,8})([^'\r\n]++)"#,
            #"(?i)((?<![A-Za-z0-9_"'-])(?:\#(name))\s{0,8}:\s{0,8})((?:(?:bearer|basic|token|apikey|api-key|bot|digest|oauth|ssws)\s{1,8})?[^\s"',;]++)"#,
        ] {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            let nsText = value as NSString
            var result = ""
            var cursor = 0
            for match in expression.matches(in: value, range: NSRange(location: 0, length: nsText.length)) {
                let range = match.range(at: 2)
                result += nsText.substring(with: NSRange(location: cursor, length: range.location - cursor))
                result += redactedHeaderValue(nsText.substring(with: range), replacement: replacement)
                cursor = range.location + range.length
            }
            value = result + nsText.substring(from: cursor)
        }
        return value
    }

    private static func redactedHeaderValue(_ value: String, replacement: String) -> String {
        let words = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = words.first else { return value }
        let hasScheme = schemeWords.contains(first.lowercased())
        let credential = hasScheme ? (words.count > 1 ? String(words[1]) : "") : value
        if credential.isEmpty || credential == replacement
            || isWholeReference(credential.trimmingCharacters(in: .whitespaces), inShell: true) { return value }
        return hasScheme ? "\(first) \(replacement)" : replacement
    }

    // MARK: - Keys and values

    /// Finds `key=value`, `key: value`, quoted forms, `--key value` and
    /// `config set key value`, and replaces the value when the key is a
    /// credential name.
    private static func redactingKeyValues(in text: String, replacement: String) -> String {
        let boundary = #"(?:^|(?<=[\s,;{(\[&?|"':=#]))"#
        // `==` compares a version (`google-auth==2.29.0`).
        let assignment = boundary + #"-{0,2}(\\?["']?)([A-Za-z_][A-Za-z0-9_.-]{0,80})\1(\s{0,8}(?::(?!//)|=(?!=))\s{0,8})"#
        // `--token value` (a flag followed by its value).
        let flag = boundary + #"-{1,2}()([A-Za-z_][A-Za-z0-9_.-]{0,80})(\s{1,8})"#
        // `set -gx NAME value`, `setenv NAME value`, `npm config set name value`.
        let setting = #"\b(?:setenv|(?:config|configure)\s{1,8}set|set(?=\s{1,8}-))((?:\s{1,8}-{1,2}[A-Za-z-]{1,20}){0,3})\s{1,8}([^\s"'=]{1,200})(\s{1,8})"#
        // `${API_KEY:-default}`.
        let shellDefault = #"\$\{()([A-Za-z_][A-Za-z0-9_]{0,80})(:?[-=?+])(?=[^}])"#
        var result = text
        for pattern in [assignment, flag, setting, shellDefault] {
            result = redactingValues(after: pattern, in: result, replacement: replacement) { key, separator, value in
                // `--password --verbose`: the next flag isn't the value.
                if separator.allSatisfy(\.isWhitespace), looksLikeFlag(value) { return false }
                // `npm run auth:login`, `docker pull auth:latest`, `fix auth: handle …`.
                if separator.trimmingCharacters(in: .whitespaces) == ":", isPlainLabel(key: key, value: value) { return false }
                return isSecretPair(key: key, value: value, inShell: true)
            }
        }
        return result
    }

    /// `--name`, `--name=…` or a single-letter flag.
    static func looksLikeFlag(_ value: String) -> Bool {
        matches(#"^(?:--[a-z][a-z0-9]*(?:-[a-z0-9]+)*(?:=.*)?|-[A-Za-z])$"#, value)
    }

    /// `auth:login` or `token:2.1`. A header such as `x-api-key:value` or a
    /// name that says password or secret is never just a label.
    private static func isPlainLabel(key: String, value: String) -> Bool {
        let segments = nameSegments(key)
        return segments.count == 1
            && !segments.contains { $0.contains("PASS") || $0.contains("PWD") || $0.contains("SECRET") }
            && matches(#"^(?:[a-z][a-z:_-]{0,11}|v?[0-9]+(?:\.[0-9]+){1,3})\*?$"#, value)
    }

    /// Replaces the value that follows each match of `pattern`. Groups 2 and 3
    /// of the pattern, when present, are the key and the separator.
    private static func redactingValues(
        after pattern: String, in text: String, replacement: String,
        when isSecret: (_ key: String, _ separator: String, _ value: String) -> Bool
    ) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let nsText = text as NSString
        let units = Array(text.utf16)
        var result = ""
        var cursor = 0
        for match in expression.matches(in: text, range: NSRange(location: 0, length: units.count)) {
            let start = match.range.location + match.range.length
            guard start >= cursor, start < units.count else { continue }
            let key = match.numberOfRanges > 3 ? nsText.substring(with: match.range(at: 2)) : "password"
            // Reading a value can take long, so only do it for names that matter.
            let segments = nameSegments(key)
            guard isSecretKeyName(key) || segments.contains(where: possibleSecretSegments.contains) else { continue }
            let separator = match.numberOfRanges > 3 ? nsText.substring(with: match.range(at: 3)) : ""
            let end = valueEnd(in: units, from: start, isShellDefault: units[match.range.location] == 0x24)
            guard end > start else { continue }
            let value = nsText.substring(with: NSRange(location: start, length: end - start))
            guard isSecret(key, separator, value) else { continue }
            result += nsText.substring(with: NSRange(location: cursor, length: start - cursor))
            let quote = value.hasPrefix("\\\"") || value.hasPrefix("\\'") ? String(value.prefix(2))
                : value.hasPrefix("\"") || value.hasPrefix("'") ? String(value.prefix(1)) : ""
            result += quote + replacement + quote
            cursor = end
        }
        return result + nsText.substring(from: cursor)
    }

    /// Where a value that starts at `start` ends. Reads quotes, `\ `, `${…}`,
    /// `$(…)` and `<…>` as a shell or JSON would.
    private static func valueEnd(in units: [UInt16], from start: Int, isShellDefault: Bool) -> Int {
        let newline: (UInt16) -> Bool = { $0 == 0x0A || $0 == 0x0D }
        func end(of closing: UInt16, from index: Int, limit: Int = .max) -> Int? {
            var i = index
            while i < units.count, !newline(units[i]), i - index < limit {
                if units[i] == closing { return i }
                i += 1
            }
            return nil
        }
        if isShellDefault { return end(of: 0x7D, from: start) ?? units.count }
        let first = units[start]
        let doubleQuote: UInt16 = 0x22, singleQuote: UInt16 = 0x27, backslash: UInt16 = 0x5C
        if first == backslash, start + 1 < units.count, units[start + 1] == doubleQuote || units[start + 1] == singleQuote {
            // `\"…\"` inside a quoted JSON body.
            var i = start + 2
            while i < units.count, !newline(units[i]) {
                if units[i] == units[start + 1] { return i + 1 }
                i += 1
            }
            return i
        }
        if first == doubleQuote || first == singleQuote {
            var i = start + 1
            while i < units.count, !newline(units[i]) {
                if first == doubleQuote, units[i] == backslash { i += 2; continue }
                if units[i] == first { return i + 1 }
                i += 1
            }
            return min(i, units.count)
        }
        if first == 0x3C, let close = end(of: 0x3E, from: start, limit: 80) { return close + 1 }
        var i = start
        var openParentheses = 0
        scan: while i < units.count {
            let unit = units[i]
            switch unit {
            case 0x20, 0x09, 0x0A, 0x0D, 0x3B, 0x26, 0x7C, 0x7D, doubleQuote, singleQuote:
                break scan
            case backslash:
                // `ab\ cd` is one word, but `\"` closes the text around it.
                guard i + 1 < units.count, !newline(units[i + 1]), units[i + 1] != doubleQuote else { break scan }
                i += 2
                continue
            case 0x2C:
                // A comma separates items unless plain text goes on behind it.
                var j = i + 1
                while j < units.count, j - i < 200, isWordUnit(units[j]) { j += 1 }
                if j == i + 1 || (j < units.count && (units[j] == 0x3D || units[j] == 0x3A)) { break scan }
            case 0x24 where i + 1 < units.count && units[i + 1] == 0x7B:
                if let close = end(of: 0x7D, from: i, limit: 200) { i = close + 1; continue }
            case 0x24 where i + 1 < units.count && units[i + 1] == 0x28:
                if let close = end(of: 0x29, from: i, limit: 200) { i = close + 1; continue }
            case 0x28:
                openParentheses += 1
            case 0x29:
                // `Bash(export TOKEN=abc)`: the bracket belongs to the rule.
                if openParentheses == 0 { break scan }
                openParentheses -= 1
            default:
                break
            }
            i += 1
        }
        return min(i, units.count)
    }

    private static func isWordUnit(_ unit: UInt16) -> Bool {
        (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
            || unit == 0x5F || unit == 0x2D || unit == 0x2E
    }

    /// Values that can't be a credential: empty, variable references, plain
    /// booleans and numbers, wildcards, key files, placeholders, and values
    /// already redacted.
    static func isHarmlessValue(_ raw: String, key: String = "", inShell: Bool = false) -> Bool {
        let value = unquoted(raw).trimmingCharacters(in: .whitespaces)
        if ["", "*", "<", ">", "<<"].contains(value) { return true }
        let lowered = value.lowercased()
        if ["true", "false", "yes", "no", "on", "off", "null", "none"].contains(lowered) { return true }
        if value.allSatisfy({ $0.isNumber || $0 == "." }) {
            // `TOKEN=100` is a setting; `DB_PASSWORD=83749201` is a password.
            let isPassword = nameSegments(key).contains { $0.hasPrefix("PASS") || $0.hasSuffix("PASS") || $0.hasSuffix("PWD") }
            return !isPassword || value.count < 4
        }
        // An auth scheme word whose credential the header rule already replaced.
        if schemeWords.contains(lowered) { return true }
        if isWholeReference(value, inShell: inShell) { return true }
        // `$(gh auth token)` asks another command.
        if inShell, value.hasPrefix("$("), value.hasSuffix(")") { return true }
        // A scheme in front of a reference: `Bearer ${TOKEN}`.
        if let space = value.firstIndex(of: " "), schemeWords.contains(value[..<space].lowercased()),
           isWholeReference(value[space...].trimmingCharacters(in: .whitespaces), inShell: inShell) { return true }
        // A path to a key file, not the key.
        if matches(#"^(?:~|\.{1,2}|\$\{?[A-Za-z_]+\}?)?/[^\s]*\.(?:json|pem|key|p8|p12|crt|cer|txt|env|ya?ml|toml|pub)$"#, value) { return true }
        // `<your token>`, `YOUR_API_KEY_HERE`, `xxxx`.
        if matches(#"^<[^<>]{1,80}>$|(?i)^your[-_ ][a-z_ -]{0,40}(?:key|token|secret|password)(?:[-_ ]here)?$|^(?:[xX]{3,}|\*{3,}|\.{3,})$"#, value) { return true }
        // A 1Password address, and words that only hold the place of a key.
        if matches(#"^op://\S+$|(?i)^(?:replace[-_ ]?me|replace[-_ ]with[-_ ][a-z_ -]{0,40}|(?:insert|enter)[-_ ]your[-_ ][a-z_ -]{0,40}|placeholder|[a-z]{2,6}[-_]\.{3})$"#, value) { return true }
        return value.contains("••••") || value.contains("[REDACTED")
    }

    static func matches(_ pattern: String, _ value: String) -> Bool {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return expression.firstMatch(in: value, range: range) != nil
    }

    static func replacing(_ pattern: String, in value: String, with template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return value }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return expression.stringByReplacingMatches(in: value, range: range, withTemplate: template)
    }
}
