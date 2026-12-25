import Foundation
import Testing
@testable import InstalloryCore

/// Shapes a credential is written in, and ordinary text that must stay
/// readable. Fakes are put together at run time so no provider-shaped literal
/// lives in the source.
private enum Made {
    static let mixed = "Ab1" + String(repeating: "x9Zq", count: 9)
    static let hex = String(repeating: "0a1b", count: 10)
    static let plain = ["Zq7", "fake", "Zq7"].joined()
    static let path = ["Zq7Rt", "2mXc9", "LbK4w", "PdV8s"].joined()
}

@Suite("Secret redaction: credential shapes")
struct SecretRedactionShapeTests {
    typealias M = AgentConfigSecretMasker
    static let s = Made.plain

    static let tokens: [String] = [
        "gsk" + "_" + Made.mixed, "xai" + "-" + Made.mixed, "tvly" + "-" + Made.mixed, "fc" + "-" + Made.hex,
        "r8" + "_" + Made.mixed, "pplx" + "-" + Made.mixed, "sk" + "_" + Made.hex, "lin" + "_api_" + Made.mixed,
        "figd" + "_" + Made.mixed, "ntn" + "_" + Made.mixed, "ATAT" + "T3x" + Made.mixed, "sbp" + "_" + Made.hex,
        "sb" + "_secret_" + Made.mixed, "GOC" + "SPX-" + Made.mixed, "ya" + "29." + Made.mixed,
        "xa" + "pp-1-" + Made.mixed, "dckr" + "_pat_" + Made.mixed, "S" + "G." + Made.mixed + "." + Made.mixed,
        "dop" + "_v1_" + Made.hex, "shp" + "at_" + Made.hex, "gl" + "sa_" + Made.mixed, "wh" + "sec_" + Made.mixed,
        "re" + "_" + "Ab12Cd34" + "_" + Made.mixed, "AS" + "IA" + "ABCDEFGHIJKLMNOP",
        "glpat" + "-" + Made.mixed + ".01.zz9tail9", "hv" + "s." + Made.mixed,
    ]

    @Test("newer token formats are redacted with no key name beside them", arguments: Self.tokens)
    func tokenFormats(token: String) {
        for text in ["echo \(token) done", "{\\\"a\\\":\\\"x\\n\(token)\\\"}", "https://h/cb%3D\(token)"] {
            let output = SecretRedaction.redact(text, replacement: "X")
            #expect(!output.contains(token.suffix(8)), "leaked: \(output)")
        }
        #expect(SecretRedaction.looksLikeToken(token))
        #expect(M.maskedPair(key: "SETTING", value: token).isLiteralSecret)
    }

    static func pem(_ begin: String, _ end: String?) -> String {
        let dashes = String(repeating: "-", count: 5)
        return "cat > k <<E\n\(dashes)BEGIN \(begin)\(dashes)\nMIIfake\(s)\nabc\(s)==\n" + (end.map { "\(dashes)END \($0)\(dashes)\nE\n&& brew install jq" } ?? "")
    }

    @Test("every kind of private key block goes", arguments: [
        "PRIVATE KEY", "ENCRYPTED PRIVATE KEY", "EC PRIVATE KEY", "RSA PRIVATE KEY", "PGP PRIVATE KEY BLOCK",
    ])
    func privateKeys(kind: String) {
        let whole = SecretRedaction.redact(Self.pem(kind, kind), replacement: "[REDACTED]")
        #expect(!whole.contains(Self.s))
        #expect(whole.contains("[REDACTED PRIVATE KEY]"))
        #expect(whole.contains("brew install jq"))
        #expect(!SecretRedaction.redact(Self.pem(kind, nil), replacement: "[REDACTED]").contains(Self.s))
    }

    static let commands: [String] = [
        "curl -H 'Authorization: ApiKey \(s)' https://x",
        "curl -H \"Authorization: Bot \(s)\" https://x",
        "curl -H 'Authorization: AWS4-HMAC-SHA256 Credential=a/b, Signature=\(s)' https://x",
        "curl -H 'Authorization: Token token=\"\(s)\"' https://x",
        "curl -H \"Authorization: Token token=\\\"\(s)\\\"\" https://x",
        "curl -H 'Cookie: a=b; other=\(s)' https://x",
        "curl -b 'sid=\(s)' https://x",
        "curl --user=me:\(s) https://x",
        "curl -u 'me:\(s)' https://x",
        "curl -u \"me:\(s) two\" https://x",
        "curl -d \"{\\\"api_key\\\": \\\"\(s)\\\"}\" https://x",
        "curl 'https://x/file?sig=\(s)\(s)&a=1'",
        "curl https://x/sse#access_token=\(s)",
        "curl https://api.telegram.org/bot123456:\(s)/getMe",
        "echo \(s) | sudo -S true",
        "echo '\(s)' | docker login -u me --password-stdin",
        "aws configure set aws_secret_access_key \(s)",
        "npm config set //npm.corp/:_authToken \(s)",
        "set -gx MY_API_KEY \(s)",
        "setenv MY_API_KEY \(s)",
        "twine upload -u me -p \(s) dist",
        "mysqldump -uroot -p\(s) db",
        "gh secret set NAME --body \(s)",
        "security add-generic-password -a me -w \(s)",
        "export JWT=\(s)",
        "security unlock-keychain -p \(s) login.keychain",
        "vault login \(s)",
        "htpasswd -b users me \(s)",
        "openssl enc -aes-256-cbc -k \(s) -in x",
        "echo \"machine h login me password \(s)\" >> ~/.netrc",
        "PASSWORD=ab,\(s) go",
        "PASSWORD=ab\\ \(s) go",
        "PASSWORD=\"ab\\\"\(s)\" go",
        "PASSWORD='\(s) go",
        "docker run --env=API_KEY=\(s) img",
        "echo ${API_KEY:-\(s)}",
        "Server=db;Uid=sa;Pwd=\(s);",
        "pip install -i https://me:p@\(s)@corp/simple",
        "psql postgresql://u:a#\(s)@h/db",
        "psql postgresql://u:a/\(s)@h/db",
        "mongosh mongodb://u:\(s)@h1:27017,h2:27017/db",
        "tool --token -\(s)",
        "curl -H x-api-key:\(s) https://x",
        "curl -H \"x-api-key:abcdef\(s)\" https://x",
        "kubectl create secret generic x --from-literal=password=\(s)",
        "pip install --index-url https://__token__:\(s)@h/simple x",
        "docker login -u me -p '\(s) two' h",
        "{\"Authorization\": \"Bearer \(s)\"}",
        "open https://mcp.zapier.com/api/mcp/s/\(s)/mcp",
        "open https://example.com/hook/\(Made.path)/run",
    ]

    @Test("each command loses its secret, twice over", arguments: Self.commands)
    func commandShapes(input: String) {
        let once = SecretRedaction.redact(input, replacement: "[REDACTED]")
        for part in [Self.s, Made.path, " two"] { #expect(!once.contains(part), "leaked: \(once)") }
        #expect(once.hasPrefix(input.prefix(4)))
        // Evidence is redacted again whenever it is read back.
        #expect(SecretRedaction.redact(once, replacement: "[REDACTED]") == once)
    }

    @Test("an all-digit password is still a password")
    func digits() {
        #expect(SecretRedaction.redact("DB_PASSWORD=83749201 go", replacement: "X") == "DB_PASSWORD=X go")
        #expect(SecretRedaction.redact("MAX_TOKEN=100 go", replacement: "X") == "MAX_TOKEN=100 go")
    }

    // MARK: - Ordinary text stays

    @Test("ordinary commands are left alone", arguments: [
        "Bash(gh auth:*)", "Bash(npm token:*)", "Bash(gcloud auth:*)", "Bash(git credential:*)",
        "Bash(security find-generic-password:*)", "Bash(npm run auth:login)",
        "pip install google-auth==2.29.0", "pip install django-rest-knox-token==4.2",
        "brew install bearer semgrep", "pip install basic requests", "npm i -g token foo-cli",
        "git commit -m 'fix auth: handle token refresh'", "gh auth login --with-token < token.txt", "vault login -method=oidc",
        "helm install x --set auth.user=me", "wget --no-auth wget", "tool --auth-type legacy run", "tool --password --verbose",
        "git clone git+ssh://git@github.com/o/r.git", "git clone ssh://git@github.com:22/o/r",
        "npm i https://registry.npmjs.org/@scope/pkg/-/pkg-1.2.3.tgz", "open https://unpkg.com/react@18.2.0/index.js",
        "npm i -g task-management-tool-number-1-forever", "docker run -p 8080:80 nginx",
        "docker run --name mysql -p3306:3306 mysql:8", "mysql -u root -p db",
        "TOKEN=${TOKEN} go", "TOKEN=$TOKEN go", "curl -H \"Authorization: Bearer $TOKEN\" https://x",
        "curl -H \"X-Api-Key: ${env:KEY}\" https://x", "TOKEN=$(gh auth token) go", "git clone https://me:${TOKEN}@h/r",
        "GOOGLE_APPLICATION_CREDENTIALS=/Users/x/key.json go", "SSH_AUTH_SOCK=/private/tmp/x go",
        "curl https://github.com/o/r/archive/0123456789abcdef0123456789abcdef01234567.tar.gz",
        "open https://x.com/InstalloryForMacRelease2026/download", "tool --token <your token> run",
    ])
    func ordinaryTextStays(text: String) {
        #expect(SecretRedaction.redact(text, replacement: "[REDACTED]") == text)
        #expect(M.redactCommand(text) == text)
    }

    @Test("settings about a credential, and placeholders, are not reported", arguments: [
        ("SSH_AUTH_SOCK", "/private/tmp/x"), ("PASSWORD_STORE_DIR", "/Users/x/.pass"), ("KEY_PATH", "/a/b/c.pem"),
        ("AUTH_MODE", "oauth"), ("PUBLIC_KEY", Made.mixed), ("API_KEY", "<your token>"),
        ("API_KEY", "YOUR_API_KEY_HERE"), ("TOKEN_URL", "https://login.example.com/token"),
        ("GOOGLE_APPLICATION_CREDENTIALS", "/Users/x/key.json"), ("DESKTOP_SESSION", "gnome"),
        ("LOG", "${LOG_LEVEL:-info}"), ("DATABASE_URL", "postgres://me@localhost/db"),
        ("API_KEY", "$TOKEN"), ("AUTH", "Bearer $TOKEN"), ("AUTH", "${USER}:${PASS}"),
    ])
    func notReported(key: String, value: String) {
        #expect(!M.maskedPair(key: key, value: value).isLiteralSecret)
    }

    @Test("credentials under plain names, and passwords that start with $, are reported", arguments: [
        ("CONNECTION_STRING", "Server=db;User Id=sa;Password=\(s);"), ("DATABASE_URL", "postgres://u:a#\(s)@h/db"),
        ("API_KEY", "$ecretPass1"), ("DB_PASSWORD", "$Password"), ("DB_PASSWORD", "$Zq7fake!"), ("DB_PASSWORD", "$SECRET!!"),
        ("KEY_PATH", s), ("AUTH_MODE", "\(s)\(s)"), ("WEBHOOK_URL", "https://example.com/abc"),
    ])
    func reported(key: String, value: String) {
        let pair = M.maskedPair(key: key, value: value)
        #expect(pair.isLiteralSecret)
        #expect(pair.maskedValue != value && !pair.maskedValue.contains(Self.s))
    }

    // MARK: - Server arguments

    static let argumentLists: [[String]] = [
        ["mcp-remote", "https://mcp.zapier.com/api/mcp/s/\(s)/mcp"],
        ["run", "exa", "--config", "{\"exaApiKey\":\"\(s)\"}"],
        ["run", "exa", "--config", "\"{\\\"exaApiKey\\\":\\\"\(s)\\\"}\""],
        ["--database-url=postgresql://u:\(s)@h/db"], ["--connection-string=postgresql://u:\(s)@h/db"],
        ["postgresql://u:a#\(s)@h/db"], ["postgresql://u:a/\(s)@h/db"], ["mongodb://u:\(s)@h1:27017,h2:27017/db"],
        ["run", "--env=API_KEY=\(s)", "img"], ["run", "-e=API_KEY=\(s)", "img"], ["build", "--build-arg=API_KEY=\(s)"],
        ["run", "-e", "DATABASE_URL=postgres://u:\(s)@h/db"], ["run", "-e", "ATLASSIAN_JWT=\(s)"],
        ["Server=db;Uid=sa;Pwd=\(s)"], ["--token", "-\(s)"], ["-k", "\(s)\(s)"], ["config", "set", "token", s],
        ["-p\(s)"], ["https://x/sse#access_token=\(s)"], ["https://\(s)@h.example/mcp"],
        ["--header", "Authorization:Bearer \(s)"],
    ]

    @Test("server arguments are masked and counted", arguments: Self.argumentLists)
    func arguments(args: [String]) {
        let result = M.maskArguments(args)
        #expect(!result.args.joined(separator: " ").contains(Self.s), "leaked: \(result.args)")
        #expect(result.foundSecret)
        #expect(result.args.count == args.count)
    }

    @Test("a long random part of a server address is hidden, but isn't counted as a key")
    func randomPath() {
        let result = M.maskArguments(["mcp-remote", "https://mcp.example.com/s/\(Made.path)/sse"])
        #expect(result.args == ["mcp-remote", "https://mcp.example.com/s/••••/sse"])
        #expect(!result.foundSecret)
    }

    @Test("ordinary server arguments stay readable", arguments: [
        ["-y", "@modelcontextprotocol/server-filesystem@1.2.3", "/Users/x/code"], ["mcp-remote", "https://mcp.example.com/sse"],
        ["run", "--rm", "-i", "-p", "8080:80", "img:1.2@sha256:abcdef"], ["exec", "npm:foo@1.2.0"], ["--auth-type", "legacy"],
        ["run", "-e", "API_KEY", "img"], ["--env=API_KEY=${API_KEY}"], ["--token", "$TOKEN"], ["-k", "/etc/key"],
        ["--api-key", "<your key>"], ["-print", "-port=8080"], ["-u", "https://x"], ["--port", "${PORT}"], ["git+ssh://git@github.com/o/r"],
    ])
    func plainArguments(args: [String]) {
        let result = M.maskArguments(args)
        #expect(result.args == args)
        #expect(!result.foundSecret)
    }

    @Test("a server address with only a token in front of @ is reported")
    func tokenOnlyURL() {
        #expect(M.urlContainsSecret("https://mytoken\(Self.s)@h.example/mcp"))
        #expect(M.urlContainsSecret("https://mcp.zapier.com/api/mcp/s/\(Self.s)/mcp"))
        #expect(!M.urlContainsSecret("https://h.example/mcp"))
    }

    @Test("a secret in a server's arguments never reaches the copied prompt")
    func promptHasNoSecret() throws {
        let home = URL(fileURLWithPath: "/Users/tester")
        let servers = [AIClient.claudeCode, .cursor].enumerated().map { index, client in
            MCPServerCollector.entry(
                name: "remote",
                definition: ["command": "npx", "args": ["-y", "mcp-remote\(index)", "https://mcp.zapier.com/api/mcp/s/\(Self.s)/mcp", "--env=API_KEY=\(Self.s)"]],
                client: client, scope: .user, file: home.appendingPathComponent("f\(index).json")
            )
        }
        let rules = AgentConfigFindingRules(
            homeDirectory: home, binarySearchDirectories: [], access: InMemoryDirectoryAccessProvider.make { _ in }
        )
        let conflict = try #require(rules.mcpFindings(for: servers).first { $0.kind == .mcpConflictingDefinitions })
        #expect(!conflict.explanation.contains(Self.s))
        #expect(!String(reflecting: servers).contains(Self.s))
    }
}

@Suite("Redaction time grows in step with the text", .serialized)
struct RedactionHostileInputTests {
    /// About 200 KB each. The limit is generous because test machines are
    /// slow; text that isn't handled in one go takes minutes at this size.
    static let inputs: [(String, String)] = [
        ("hex", String(repeating: "0123456789abcdef", count: 12_500)),
        ("letters", String(repeating: "a", count: 200_000)),
        ("dotted", String(repeating: "a.b-", count: 50_000)),
        ("schemes", String(repeating: "http://", count: 28_000)),
        ("at signs", "http://a:b/" + String(repeating: "@", count: 200_000)),
        ("equals", String(repeating: "a=", count: 100_000)),
        ("keys", String(repeating: "token=", count: 33_000)),
        ("commas", "token=" + String(repeating: "a,", count: 100_000)),
        ("web token starts", String(repeating: "-eyJabcdefgh", count: 16_000)),
        ("open braces", String(repeating: "${a-", count: 50_000)),
        ("open quotes", String(repeating: "token=\"", count: 28_000)),
        ("key starts", String(repeating: "-----BEGIN PRIVATE KEY", count: 9_000)),
        ("spaces", "token" + String(repeating: " ", count: 200_000)),
        ("words", String(repeating: "curl -u echo printf mysql config set ", count: 5_400)),
        ("homes", String(repeating: "/Users/", count: 28_000)),
        ("sk", String(repeating: "sk-", count: 66_000)),
        ("headers", String(repeating: "\"cookie:\\", count: 20_000)),
    ]

    @Test("200 KB of awkward text is quick", arguments: Self.inputs.map(\.0))
    func hostile(name: String) throws {
        let text = try #require(Self.inputs.first { $0.0 == name }?.1)
        let start = Date()
        _ = SecretRedaction.redact(text, replacement: "X")
        let core = Date().timeIntervalSince(start)
        _ = AgentConfigSecretMasker.maskArguments([text, "-e", text])
        _ = AgentConfigSecretMasker.maskedPair(key: "NAME", value: text)
        _ = AgentConfigSecretMasker.redactCommand(text)
        _ = ProvenanceRedactor(homeDirectory: URL(fileURLWithPath: "/Users/t")).redactText(text)
        let all = Date().timeIntervalSince(start)
        #expect(all < 20, "\(name): core \(core) s, all \(all) s")
    }
}
