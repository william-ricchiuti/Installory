import Foundation
import Testing
@testable import InstalloryCore

@Suite("Home folder names in text")
struct HomeFolderNameTests {
    let prompt = HomePathRedactor(homeDirectory: URL(fileURLWithPath: "/Users/tester"))
    let history = ProvenanceRedactor(homeDirectory: URL(fileURLWithPath: "/Users/tester"))

    @Test("the account name goes whatever follows it", arguments: [
        ("in /Users/tester.", "in ~."), ("“/Users/tester”", "“~”"), ("Bash(ls /Users/tester*)", "Bash(ls ~*)"),
        ("</Users/tester>", "<~>"), ("HOME=/Users/tester&x", "HOME=~&x"), ("/users/tester/x", "~/x"),
        ("projects/-Users-tester-code", "projects/-Users-you-code"), ("file:///Users/tester/x", "file://~/x"),
        ("/Volumes/B/Users/tester/x", "/Volumes/B/Users/you/x"), ("/Users/tester2/x", "/Users/tester2/x"),
        ("Read(//Users/tester/code/**)", "Read(~/code/**)"), ("/Users/tester.old/x", "/Users/tester.old/x"),
    ])
    func promptText(input: String, expected: String) { #expect(prompt.redact(text: input) == expected) }

    @Test("a path shown on its own ignores case")
    func displayIgnoresCase() {
        #expect(prompt.display(path: "/users/Tester/x") == "~/x")
        #expect(prompt.display(path: "/Users/tester2") == "/Users/tester2")
    }

    @Test("history loses the account name and keeps the command", arguments: [
        ("cd /Users/tester && npm i -g x", "cd ~ && npm i -g x"),
        ("cd /Users/bob && brew install jq", "cd ~ && brew install jq"),
        ("cd /Users/bob && cat a/b && brew install jq", "cd ~ && cat a/b && brew install jq"),
        ("cd /Users/bob; brew install hashicorp/tap/terraform", "cd ~; brew install hashicorp/tap/terraform"),
        ("cp /Users/bob foo/bar", "cp ~ foo/bar"),
        ("cd /Users/John\\ Smith/x && brew install jq", "cd ~/x && brew install jq"),
        ("cd \"/Users/John Smith\" && brew install jq", "cd \"~\" && brew install jq"),
        ("in /Users/John Smith/x", "in ~/x"), ("ls /Users/Shared/x", "ls /Users/Shared/x"),
    ])
    func historyText(input: String, expected: String) { #expect(history.redactText(input) == expected) }

    @Test("a folder path with a space in the account name")
    func pathWithSpace() { #expect(history.redactPath("/Users/john van dyke/work") == "~/work") }
}
