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
            #expect(ReverseDependencyIndex(packages: [library, user]).hostedPackages(of: library) == [user])
            // A database is never safe: it runs in the background.
            let alone: RemovalSafety = library.name.hasPrefix("postgresql") ? .caution : .safe
            #expect(testVerdict(library, in: [library]).safety == alone, "\(library.name) alone")
        }
    }

    @Test("pnpm, Bun and nvm are needed by the npm packages in their own folders", arguments: [
        ("pnpm", "/Users/demo/Library/pnpm/global/5/node_modules"),
        ("pnpm", "/Users/demo/.local/share/pnpm/global/5/node_modules"),
        ("bun", "/Users/demo/.bun/install/global/node_modules"),
        ("nvm", "/Users/demo/.nvm/versions/node/v22.1.0/lib/node_modules"),
        ("nvm", "/Users/demo/.config/nvm/versions/node/v22.1.0/lib/node_modules"),
    ])
    func nodeToolsHostTheirGlobals(tool: String, folder: String) {
        let formula = testRow(.brew, tool)
        let inside = testRow(.npm, "vercel", folder)
        let elsewhere = testRow(.npm, "vercel", "/opt/homebrew/lib/node_modules")
        #expect(ReverseDependencyIndex(packages: [formula, inside, elsewhere]).hostedPackages(of: formula) == [inside])
        #expect(testVerdict(formula, in: [formula, inside]).reasons.first?.contains("vercel (npm)") == true)
    }

    @Test("a settings folder, skill or extension with a package's name isn't a second copy of it")
    func duplicatesIgnoreAgentRows() {
        let cask = testRow(.brewCask, "cursor")
        for other in [testRow(.agentCli, "Cursor", "/Users/demo/.cursor"), testRow(.agentSkill, "cursor"),
                      testRow(.editorExtension, "cursor")] {
            #expect([cask, other].crossManagerDuplicates().isEmpty)
        }
        let npm = testRow(.npm, "cursor", "/opt/homebrew/lib/node_modules")
        let groups = [cask, npm, testRow(.agentCli, "cursor", "/Users/demo/.cursor")].crossManagerDuplicates()
        #expect(groups.map(\.packages) == [[cask, npm]])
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
