import Foundation
import Testing
@testable import InstalloryCore

@Suite("Bundled descriptions file")
struct BundledDescriptionsTests {
    private static let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // InstalloryCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // Installory
        .deletingLastPathComponent()
        .appendingPathComponent("App/Resources/descriptions.json")

    private struct Corpus: Decodable {
        let counts: [String: Int]
        let descriptions: [String: String]
    }

    @Test("Every entry is one line of text, not markup or a placeholder")
    func entriesAreReadable() throws {
        let corpus = try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: Self.url))
        #expect(corpus.descriptions.count > 30_000)
        #expect(corpus.counts.values.reduce(0, +) == corpus.descriptions.count)

        let markup = ["![", "](", "<img", "<p>", "<p ", "<a ", "<h1", "<div", "```"]
        var problems: [String] = []
        for (key, text) in corpus.descriptions {
            let isRegistryText = key.hasPrefix("npm:") || key.hasPrefix("pip:")
            let hasControls = text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) && $0 != "\u{200D}" && $0 != "\u{200C}" }
            if text.trimmingCharacters(in: .whitespaces).isEmpty || text.count > 201 || hasControls
                || (isRegistryText && markup.contains(where: text.contains))
                || (isRegistryText && text.lowercased().contains("add your description here")) {
                problems.append("\(key): \(text.prefix(80))")
            }
        }
        #expect(problems.isEmpty, "\(problems.sorted().prefix(20))")
    }

    @Test("Popular command-line tools have their own description")
    func popularToolsAreDescribed() throws {
        let store = try DescriptionStore(contentsOf: Self.url)
        for name in ["@anthropic-ai/claude-code", "opencode-ai", "pnpm", "yarn", "vercel", "vue-tsc", "json-server"] {
            #expect(store.description(for: .npm, name: name) != nil, "npm \(name)")
        }
        for name in ["ripgrep", "bat", "fd-find", "du-dust", "git-delta", "nu", "cargo-edit"] {
            #expect(store.description(for: .cargo, name: name) != nil, "cargo \(name)")
        }
    }
}
