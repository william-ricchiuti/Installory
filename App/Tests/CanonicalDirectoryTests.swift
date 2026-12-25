import Foundation
import InstalloryCore
import Testing
@testable import Installory

@Suite("Canonical directories")
struct CanonicalDirectoryTests {
    @Test("APP25-011: Apple Silicon offers both native and Rosetta Homebrew roots")
    func appleSiliconIncludesBothHomebrewRoots() {
        let paths = CanonicalDirectory.all(isAppleSilicon: true).map(\.path)

        #expect(paths.contains("/opt/homebrew"))
        #expect(paths.contains("/usr/local"))
    }

    @Test("Intel offers the Intel Homebrew root once")
    func intelIncludesUsrLocalOnce() {
        let paths = CanonicalDirectory.all(isAppleSilicon: false).map(\.path)

        #expect(paths.filter { $0 == "/usr/local" }.count == 1)
        #expect(!paths.contains("/opt/homebrew"))
    }

    @Test("UV-F1: canonical uv grant unlocks persistent tools and managed Python")
    func uvGrantCoversToolsAndManagedPython() throws {
        let home = UserHome.directory.path
        let directory = try #require(
            CanonicalDirectory.all(isAppleSilicon: true).first {
                $0.path == "\(home)/.local/share/uv"
            }
        )

        #expect(directory.managers == [.uv, .pip])
        #expect(GrantedDirectory(path: directory.path, bookmark: Data()).managersUnlocked == "uv tools, pip")
    }

    @Test("A granted folder only claims the tools it can show")
    func grantedFolderDescriptions() {
        let home = UserHome.directory.path
        func text(_ path: String) -> String {
            GrantedDirectory(path: path, bookmark: Data()).managersUnlocked
        }
        #expect(text(home) == "Every tool in your home folder")
        #expect(text(home + "/.claude/skills") == "Agent Skills")
        #expect(text(home + "/Projects") == "Projects and tools inside it")
        #expect(text("/opt/homebrew") == "Homebrew, pip, npm, RubyGems")
        #expect(text("/usr/local/lib") == "Homebrew, pip, npm, RubyGems")
        // A name that only starts like a tool folder is not that tool folder.
        #expect(text(home + "/.gemini") == "Projects and tools inside it")
        #expect(text(home + "/.gem/ruby") == "RubyGems")
    }

    @Test("Every tool folder the scanners read can be allowed by itself")
    func offersNewerToolFolders() {
        let home = UserHome.directory.path
        let offered = Dictionary(
            uniqueKeysWithValues: CanonicalDirectory.all(isAppleSilicon: true).map { ($0.path, $0.managers) }
        )
        #expect(offered[home + "/.local/pipx"] == [.pipx])
        #expect(offered[home + "/Library/Application Support/pipx"] == [.pipx])
        for folder in [
            "/.local/share/fnm", "/Library/Application Support/fnm", "/.nodenv", "/.npm-global", "/.bun",
            "/Library/pnpm",
        ] {
            #expect(offered[home + folder] == [.npm], "\(folder)")
        }
        #expect(offered[home + "/.asdf"] == [.pip, .npm, .gem])
        #expect(offered[home + "/.local/share/mise"] == [.pip, .npm, .gem])
    }

    @Test("UV-F1: uv manager has concise accessible display metadata")
    func uvDisplayMetadata() {
        #expect(PackageManager.uv.displayName == "uv tools")
        #expect(PackageManager.uv.badgeLabel == "uv")
        #expect(PackageManager.uv.sidebarSymbol == "terminal")
    }
}
