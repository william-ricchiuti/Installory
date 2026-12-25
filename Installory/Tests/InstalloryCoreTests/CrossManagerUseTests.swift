import Foundation
import Testing
@testable import InstalloryCore

@Suite("Verdicts: packages used by other managers' packages")
struct CrossManagerUseTests {
    @Test("a gem in the home folder protects the gems it uses from the main Ruby, and the other way round")
    func gemsAcrossFolders() {
        let main = "/opt/homebrew/lib/ruby/gems/3.4.0/specifications"
        for home in ["/Users/demo/.gem/ruby/3.4.0/specifications", "/Users/demo/.local/share/gem/ruby/3.4.0/specifications"] {
            for (from, to) in [(home, main), (main, home), (home, home), (main, main)] {
                let jekyll = testRow(.gem, "jekyll", from, deps: ["kramdown"])
                let kramdown = testRow(.gem, "kramdown", to)
                expectNotSafe(kramdown, in: [jekyll, kramdown])
                #expect(ReverseDependencyIndex(packages: [jekyll, kramdown]).dependents(of: kramdown) == [jekyll])
            }
        }
    }

    @Test("gems of another Ruby version, or of two separate Rubies, are not linked")
    func gemsStayApart() {
        let kramdown = testRow(.gem, "kramdown", "/opt/homebrew/lib/ruby/gems/3.4.0/specifications")
        for other in ["/Users/demo/.gem/ruby/2.6.0/specifications",
                      "/Users/demo/.rbenv/versions/3.4.1/lib/ruby/gems/3.4.0/specifications"] {
            let jekyll = testRow(.gem, "jekyll", other, deps: ["kramdown"])
            #expect(testVerdict(kramdown, in: [jekyll, kramdown]).safety == .safe, "\(other)")
        }
    }

    @Test("Homebrew Ruby is named as needed by gems in the home folder of the same version")
    func rubyHostsHomeGems() {
        let ruby = testRow(.brew, "ruby", version: "3.4.7")
        let same = testRow(.gem, "jekyll", "/Users/demo/.gem/ruby/3.4.0/specifications")
        let system = testRow(.gem, "rouge", "/Users/demo/.gem/ruby/2.6.0/specifications")
        #expect(ReverseDependencyIndex(packages: [ruby, same, system]).hostedPackages(of: ruby) == [same])
        #expect(testVerdict(ruby, in: [ruby, same]).reasons.first?.contains("jekyll (gem)") == true)
    }

    @Test("an editor's app is needed by its own extensions only")
    func editorsHostExtensions() {
        let code = testRow(.brewCask, "visual-studio-code")
        let cursor = testRow(.brewCask, "cursor")
        let python = testRow(.editorExtension, "ms-python.python", "/Users/demo/.vscode/extensions")
        let index = ReverseDependencyIndex(packages: [code, cursor, python])
        #expect(index.hostedPackages(of: code) == [python])
        #expect(index.hostedPackages(of: cursor).isEmpty)
        #expect(testVerdict(code, in: [code, cursor, python]).reasons.first?.contains("ms-python.python (extension)") == true)
    }

    @Test("a library that a package from another manager calls is not safe")
    func librariesAcrossManagers() {
        let python = "/Users/demo/.pyenv/versions/3.12.1/bin/python"
        let pairs = [
            (testRow(.brew, "graphviz"), testRow(.pip, "graphviz", python)),
            (testRow(.brew, "postgresql@16"), testRow(.gem, "pg", "/Users/demo/.gem/ruby/3.4.0/specifications")),
            (testRow(.brew, "libmagic"), testRow(.pip, "python_magic", python)),
            (testRow(.brew, "vips"), testRow(.pip, "pyvips", python)),
        ]
        for (library, user) in pairs {
            expectNotSafe(library, in: [library, user])
            #expect(testVerdict(library, in: [library]).safety == .safe, "\(library.name) alone")
        }
    }

    @Test("packagesNeeding combines dependents and hosted packages without repeats")
    func packagesNeeding() {
        let ruby = testRow(.brew, "ruby", version: "3.4.7")
        let vim = testRow(.brew, "vim", deps: ["ruby"])
        let gem = testRow(.gem, "rails", "/opt/homebrew/lib/ruby/gems/3.4.0/specifications")
        let index = ReverseDependencyIndex(packages: [ruby, vim, gem])
        #expect(index.packagesNeeding(ruby) == [vim, gem])
        #expect(index.packagesNeeding(gem).isEmpty)
    }
}
