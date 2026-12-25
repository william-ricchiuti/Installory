import Foundation

/// A key or password written in a settings file outside its MCP servers and
/// `env` section, for example `provider.anthropic.options.apiKey` in opencode's
/// config or a model provider's token in Codex's.
public struct SettingsSecret: Sendable, Equatable, Hashable {
    public let file: URL
    /// Where in the file it is, with the masked value. Never the raw value.
    public let value: MaskedValue

    public init(file: URL, value: MaskedValue) {
        self.file = file.standardizedFileURL
        self.value = value
    }
}

/// Walks a parsed settings file looking for literal credentials.
enum SettingsSecretFinder {
    private static let maximumDepth = 12
    private static let maximumResults = 50

    /// - Parameter skipping: Top-level keys another collector already reads.
    static func find(in root: [String: Any], file: URL, skipping: Set<String> = []) -> [SettingsSecret] {
        var found: [SettingsSecret] = []
        for key in root.keys.sorted() where !skipping.contains(key) {
            walk(root[key], key: key, path: [key], depth: 0, file: file, into: &found)
        }
        return found
    }

    private static func walk(
        _ value: Any?, key: String, path: [String], depth: Int, file: URL, into found: inout [SettingsSecret]
    ) {
        guard depth < maximumDepth, found.count < maximumResults else { return }
        if let object = value as? [String: Any] {
            // These hold the names of environment variables, not values.
            guard !namesAVariable(key) else { return }
            for child in object.keys.sorted() {
                walk(object[child], key: child, path: path + [child], depth: depth + 1, file: file, into: &found)
            }
        } else if let array = value as? [Any] {
            for item in array {
                walk(item, key: key, path: path, depth: depth + 1, file: file, into: &found)
            }
        } else if let text = value as? String, isSecret(key: key, value: text) {
            let masked = AgentConfigSecretMasker.maskedPair(key: key, value: text)
            let entry = SettingsSecret(file: file, value: MaskedValue(
                key: path.joined(separator: "."), maskedValue: masked.maskedValue, isLiteralSecret: true
            ))
            if !found.contains(entry) { found.append(entry) }
        }
    }

    /// Settings files are full of names like `auth_method = "chatgpt"`, so a
    /// name alone isn't enough: the value also has to look like more than a
    /// setting. Known token formats count under any name.
    static func isSecret(key: String, value: String) -> Bool {
        guard !namesAVariable(key), AgentConfigSecretMasker.maskedPair(key: key, value: value).isLiteralSecret else {
            return false
        }
        if AgentConfigSecretMasker.looksLikeToken(value) { return true }
        if value.contains("://") { return AgentConfigSecretMasker.urlContainsSecret(value) }
        if ["/", "~/", "./", "../"].contains(where: value.hasPrefix) { return false }
        let isSettingWord = value.count < 24 && value.allSatisfy { $0.isLetter || $0 == "-" || $0 == "_" || $0 == " " }
        return value.count >= 8 && !isSettingWord
    }

    private static func namesAVariable(_ key: String) -> Bool {
        let name = key.lowercased().replacingOccurrences(of: "-", with: "_")
        return name.hasSuffix("env_var") || name.hasSuffix("envvar") || name.hasSuffix("env_vars")
            || name.hasSuffix("env_key") || name.hasSuffix("envkey") || name.hasPrefix("env_http_headers")
            || name.hasSuffix("keyenv")
            // Programs and files that supply a key, not the key.
            || ["helper", "command", "cmd", "path", "file"].contains(where: name.hasSuffix)
    }
}
