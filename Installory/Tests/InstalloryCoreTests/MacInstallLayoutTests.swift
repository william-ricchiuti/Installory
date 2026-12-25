import Foundation
import Testing
@testable import InstalloryCore

/// Folder layouts as the package managers really write them on a Mac.
@Suite("Mac install layouts")
struct MacInstallLayoutTests {
    private typealias Builder = InMemoryDirectoryAccessProvider.Builder

    private let home = URL(fileURLWithPath: "/Users/demo")

    private func url(_ path: String) -> URL {
        URL(fileURLWithPath: path.hasPrefix("~") ? home.path + path.dropFirst() : path)
    }

    private func provider(_ fill: (inout Builder) -> Void) -> InMemoryDirectoryAccessProvider {
        .make(fill)
    }

    private func metadata(_ name: String, _ version: String, _ more: String = "") -> Data {
        Data("Metadata-Version: 2.1\nName: \(name)\nVersion: \(version)\n\(more)\n".utf8)
    }

    private func package(_ name: String, _ version: String = "1.0.0") -> Data {
        Data(#"{"name":"\#(name)","version":"\#(version)"}"#.utf8)
    }

    private func npm(_ access: any DirectoryAccessProvider) async throws -> [Package] {
        try await NpmScanner(directoryAccess: access, homeDirectory: home, environment: .empty).scan()
    }

    private func pipx(_ access: any DirectoryAccessProvider) -> PipxScanner {
        PipxScanner(directoryAccess: access, homeDirectory: home, environment: .empty)
    }

    private func uv(_ access: any DirectoryAccessProvider) -> UvToolScanner {
        UvToolScanner(homeDirectory: home, environment: .empty, directoryAccess: access)
    }

    private func pip(_ access: any DirectoryAccessProvider, roots: [URL] = []) async throws -> [Package] {
        try await PipScanner(
            discovery: PythonInterpreterDiscovery(
                directoryAccess: access,
                homeDirectory: home,
                environment: .empty,
                projectVenvRoots: roots
            ),
            parser: DistInfoParser(directoryAccess: access),
            directoryAccess: access
        ).scan()
    }

    private func brew(_ access: any DirectoryAccessProvider, prefixes: Set<String> = ["/opt/homebrew"]) async throws -> [Package] {
        try await BrewScanner(
            pathDiscovery: PathDiscovery(environment: .empty, homeDirectory: home, checkExists: prefixes.contains),
            directoryAccess: access,
            applicationDirectories: []
        ).scan()
    }

    private func read(_ trace: DirectoryAccessTrace, under path: String) -> [String] {
        trace.entries
            .filter { [.contents, .data].contains($0.operation) }
            .map { $0.url.path }
            .filter { $0.hasPrefix(url(path).path) }
    }

    // MARK: - pipx

    @Test("pipx tools are found in every default folder pipx uses", arguments: [
        "~/.local/pipx", "~/Library/Application Support/pipx", "~/.local/share/pipx",
    ])
    func pipxDefaultFolders(root: String) async throws {
        let access = provider { b in
            b.addFile(
                at: url("\(root)/venvs/black/lib/python3.13/site-packages/black-25.1.0.dist-info/METADATA"),
                data: metadata("black", "25.1.0", "Requires-Dist: click\nRequires-Dist: aiohttp; extra == \"d\"")
            )
        }
        #expect(await pipx(access).isAvailable())
        let tool = try #require(try await pipx(access).scan().first)
        #expect(tool.name == "black")
        #expect(tool.qualifier == url("\(root)/venvs/black").path)
        #expect(tool.sizeBytes != nil)
        #expect(tool.dependencies == ["click"])
        #expect(PathDiscovery(environment: .empty, homeDirectory: home, checkExists: { access.fileExists(at: URL(fileURLWithPath: $0)) })
            .locate(.pipxVenvs)?.path == url("\(root)/venvs").path)
    }

    @Test("a pipx folder linked from another one is listed once")
    func pipxLinkedHome() async throws {
        let access = provider { b in
            b.addFile(
                at: url("~/.local/pipx/venvs/black/lib/python3.13/site-packages/black-25.1.0.dist-info/METADATA"),
                data: metadata("black", "25.1.0")
            )
            b.addSymlink(at: url("~/.local/share/pipx"), target: url("~/.local/pipx"))
        }
        #expect(try await pipx(access).scan().count == 1)
    }

    // MARK: - npm globals

    @Test("npm globals are found under every Node version manager", arguments: [
        "~/.nvm/versions/node/v22.1.0/lib/node_modules",
        "~/.config/nvm/versions/node/v22.1.0/lib/node_modules",
        "~/.local/share/fnm/node-versions/v22.1.0/installation/lib/node_modules",
        "~/Library/Application Support/fnm/node-versions/v22.1.0/installation/lib/node_modules",
        "~/.nodenv/versions/22.1.0/lib/node_modules",
        "~/.asdf/installs/nodejs/22.1.0/lib/node_modules",
        "~/.asdf/installs/nodejs/22.1.0/.npm/lib/node_modules",
        "~/.local/share/mise/installs/node/22.1.0/lib/node_modules",
        "~/.volta/tools/image/packages/eslint/lib/node_modules",
        "~/.npm-global/lib/node_modules",
    ])
    func npmGlobalFolders(folder: String) async throws {
        let access = provider { b in
            b.addFile(at: url("\(folder)/eslint/package.json"), data: package("eslint", "9.0.0"))
        }
        let found = try await npm(access)
        #expect(found.map(\.id) == ["npm:\(url(folder).path):eslint"])
        #expect(found.first?.isReadOnly == false)
    }

    @Test("a scoped Volta package is found")
    func voltaScopedPackage() async throws {
        let folder = "~/.volta/tools/image/packages/@anthropic-ai/claude-code/lib/node_modules"
        let access = provider { b in
            b.addFile(
                at: url("\(folder)/@anthropic-ai/claude-code/package.json"),
                data: package("@anthropic-ai/claude-code")
            )
        }
        #expect(try await npm(access).map(\.name) == ["@anthropic-ai/claude-code"])
    }

    @Test("mise's version links don't rename or repeat packages")
    func miseVersionLinks() async throws {
        let access = provider { b in
            b.addFile(
                at: url("~/.local/share/mise/installs/node/22.1.0/lib/node_modules/eslint/package.json"),
                data: package("eslint")
            )
            b.addSymlink(
                at: url("~/.local/share/mise/installs/node/22"),
                target: url("~/.local/share/mise/installs/node/22.1.0")
            )
        }
        #expect(try await npm(access).map(\.qualifier)
            == [url("~/.local/share/mise/installs/node/22.1.0/lib/node_modules").path])
    }

    @Test("Bun and pnpm globals are listed, but never offered to npm for removal")
    func bunAndPnpmGlobals() async throws {
        let bun = "~/.bun/install/global"
        let pnpm = "~/Library/pnpm/global/5"
        let access = provider { b in
            b.addFile(at: url("\(bun)/package.json"), data: Data(#"{"dependencies":{"prettier":"^3"}}"#.utf8))
            b.addFile(at: url("\(bun)/node_modules/prettier/package.json"), data: package("prettier"))
            b.addFile(at: url("\(bun)/node_modules/pulled-in/package.json"), data: package("pulled-in"))
            b.addFile(
                at: url("\(pnpm)/.pnpm/tsx@4.0.0/node_modules/tsx/package.json"),
                data: package("tsx", "4.0.0")
            )
            b.addSymlink(
                at: url("\(pnpm)/node_modules/tsx"),
                target: url("\(pnpm)/.pnpm/tsx@4.0.0/node_modules/tsx")
            )
        }
        let found = try await npm(access)
        #expect(Set(found.map(\.name)) == ["prettier", "tsx"])
        #expect(found.allSatisfy { $0.isReadOnly })
        #expect(found.allSatisfy { ScriptGenerator().removalCommand(for: $0) == nil })
    }

    @Test("an aliased npm package keeps the name npm knows it by")
    func npmAlias() async throws {
        let access = provider { b in
            b.addFile(at: url("/opt/homebrew/lib/node_modules/typescript/package.json"), data: package("typescript", "5.9.0"))
            b.addFile(at: url("/opt/homebrew/lib/node_modules/ts4/package.json"), data: package("typescript", "4.9.5"))
        }
        let old = try #require(try await npm(access).first { $0.version == "4.9.5" })
        #expect(old.name == "ts4")
    }

    @Test("an npm package with odd or missing fields is still listed")
    func npmOddManifest() async throws {
        let access = provider { b in
            b.addFile(
                at: url("/opt/homebrew/lib/node_modules/legacy/package.json"),
                data: Data(#"{"name":"legacy","version":"0.1.0","dependencies":[]}"#.utf8)
            )
            b.addFile(at: url("/opt/homebrew/lib/node_modules/local/package.json"), data: Data(#"{"name":"local"}"#.utf8))
        }
        #expect(try await npm(access).map { "\($0.name) \($0.version)" } == ["legacy 0.1.0", "local unknown"])
    }

    // MARK: - Links into personal folders

    @Test("npm link into Documents is listed by name and nothing behind it is read")
    func npmLinkIntoDocuments() async throws {
        let trace = DirectoryAccessTrace()
        let access = provider { b in
            b.addFile(at: url("~/Documents/project/package.json"), data: package("project"))
            b.addSymlink(at: url("/opt/homebrew/lib/node_modules/project"), target: url("~/Documents/project"))
            b.addFile(at: url("~/documents/other/package.json"), data: package("other"))
            b.addSymlink(at: url("/opt/homebrew/lib/node_modules/other"), target: url("~/documents/other"))
        }
        let found = try await npm(TracingDirectoryAccessProvider(base: access, trace: trace))
        #expect(found.map { "\($0.name) \($0.version)" } == ["other unknown", "project unknown"])
        #expect(read(trace, under: "/opt/homebrew/lib/node_modules/project").isEmpty)
        #expect(read(trace, under: "/opt/homebrew/lib/node_modules/other").isEmpty)
    }

    @Test("project folders linked from home into Documents aren't opened")
    func venvBehindLinkIntoDocuments() async throws {
        let site = "lib/python3.13/site-packages/flask-3.1.0.dist-info/METADATA"
        let access = provider { b in
            for project in ["~/Documents/code", "~/Documents/env-only"] {
                b.addFile(at: url("\(project)/.venv/pyvenv.cfg"), data: Data())
                b.addFile(at: url("\(project)/.venv/bin/python3"), data: Data())
                b.addFile(at: url("\(project)/.venv/\(site)"), data: metadata("flask", "3.1.0"))
            }
            b.addSymlink(at: url("~/code"), target: url("~/Documents/code"))
            b.addDirectory(at: url("~/app"))
            b.addSymlink(at: url("~/app/.venv"), target: url("~/Documents/env-only/.venv"))
        }
        for root in ["~", "/Users"] {
            let trace = DirectoryAccessTrace()
            let found = try await pip(TracingDirectoryAccessProvider(base: access, trace: trace), roots: [url(root)])
            #expect(found.isEmpty)
            #expect(read(trace, under: "~/Documents").isEmpty)
            #expect(read(trace, under: "~/code").isEmpty)
            #expect(read(trace, under: "~/app/.venv").isEmpty)
        }
        // A folder the user picks on purpose is still scanned.
        #expect(try await pip(access, roots: [url("~/Documents")]).map(\.name) == ["flask", "flask"])
        #expect(try await pip(access, roots: [url("~/code")]).map(\.name) == ["flask"])
    }

    // MARK: - Python

    @Test("packages added to Homebrew's Python are found outside its own folder")
    func homebrewPython() async throws {
        let keg = "/opt/homebrew/Cellar/python@3.14/3.14.2"
        let shared = "/opt/homebrew/lib/python3.14/site-packages"
        let access = provider { b in
            b.addFile(at: url("\(keg)/Frameworks/Python.framework/Versions/3.14/bin/python3.14"), data: Data())
            for name in ["python3", "python3.14"] {
                b.addSymlink(
                    at: url("\(keg)/bin/\(name)"),
                    target: url("\(keg)/Frameworks/Python.framework/Versions/3.14/bin/python3.14")
                )
                b.addSymlink(at: url("/opt/homebrew/bin/\(name)"), target: url("\(keg)/bin/\(name)"))
            }
            b.addSymlink(at: url("/opt/homebrew/opt/python@3.14"), target: url(keg))
            b.addSymlink(at: url("/opt/homebrew/opt/python@3"), target: url(keg))
            b.addFile(at: url("\(keg)/lib/python3.14/site-packages/pip-25.3.dist-info/METADATA"), data: metadata("pip", "25.3"))
            b.addSymlink(
                at: url("\(shared)/pip-25.3.dist-info"),
                target: url("\(keg)/lib/python3.14/site-packages/pip-25.3.dist-info")
            )
            b.addFile(at: url("\(shared)/requests-2.32.5.dist-info/METADATA"), data: metadata("requests", "2.32.5"))
            b.addFile(
                at: url("\(shared)/requests-2.32.5.dist-info/RECORD"),
                data: Data("requests/__init__.py,,\n../../../bin/requests,,\n".utf8)
            )
            b.addFile(at: url("\(shared)/requests/__init__.py"), data: Data(), logicalSizeBytes: 40)
            b.addFile(at: url("/opt/homebrew/bin/requests"), data: Data(), logicalSizeBytes: 2)
        }
        let found = try await pip(access)
        #expect(found.map(\.id) == [
            "pip:/opt/homebrew/opt/python@3.14/bin/python3.14:pip",
            "pip:/opt/homebrew/opt/python@3.14/bin/python3.14:requests",
        ])
        #expect(found.last?.sizeBytes == 42)
    }

    @Test("virtual environments are found although their Python is a link", arguments: [
        "/opt/homebrew/opt/python@3.13/bin/python3.13",
        "~/.local/share/uv/python/cpython-3.13.5-macos-aarch64-none/bin/python3.13",
    ])
    func realVirtualEnvironments(base: String) async throws {
        let access = provider { b in
            b.addFile(at: url(base), data: Data())
            for project in ["api", "web"] {
                let venv = "~/\(project)/.venv"
                b.addFile(at: url("\(venv)/pyvenv.cfg"), data: Data())
                b.addSymlink(at: url("\(venv)/bin/python"), target: url(base))
                b.addSymlink(at: url("\(venv)/bin/python3"), target: url("\(venv)/bin/python"))
                b.addFile(
                    at: url("\(venv)/lib/python3.13/site-packages/flask-3.1.0.dist-info/METADATA"),
                    data: metadata("flask", "3.1.0")
                )
            }
        }
        #expect(try await pip(access, roots: [home]).map(\.qualifier) == [
            url("~/api/.venv/bin/python").path, url("~/web/.venv/bin/python").path,
        ])
    }

    @Test("a pyenv virtualenv and its base Python are both listed")
    func pyenvVirtualenv() async throws {
        let base = "~/.pyenv/versions/3.11.7"
        let access = provider { b in
            b.addFile(at: url("\(base)/bin/python"), data: Data())
            b.addFile(at: url("\(base)/lib/python3.11/site-packages/numpy-2.0.0.dist-info/METADATA"), data: metadata("numpy", "2.0.0"))
            b.addFile(at: url("\(base)/envs/site-2.0/pyvenv.cfg"), data: Data())
            b.addSymlink(at: url("\(base)/envs/site-2.0/bin/python"), target: url("\(base)/bin/python"))
            b.addFile(
                at: url("\(base)/envs/site-2.0/lib/python3.11/site-packages/flask-3.1.0.dist-info/METADATA"),
                data: metadata("flask", "3.1.0")
            )
            b.addSymlink(at: url("~/.pyenv/versions/site-2.0"), target: url("\(base)/envs/site-2.0"))
        }
        #expect(Set(try await pip(access).map(\.name)) == ["numpy", "flask"])
    }

    @Test("Python folders named after something else, or from another manager, are read", arguments: [
        "~/.pyenv/versions/miniconda3-3.12-24.9.2-0",
        "~/.pyenv/versions/anaconda3-2024.10-1",
        "~/.asdf/installs/python/3.12.4",
        "~/.local/share/mise/installs/python/3.12.4",
        "/Library/Frameworks/Python.framework/Versions/3.12",
    ])
    func pythonFolders(root: String) async throws {
        let access = provider { b in
            b.addFile(at: url("\(root)/bin/python"), data: Data())
            b.addSymlink(at: url("\(root)/lib/python3.1"), target: url("\(root)/lib/python3.12"))
            b.addFile(at: url("\(root)/lib/python3.12/site-packages/numpy-2.0.0.dist-info/METADATA"), data: metadata("numpy", "2.0.0"))
        }
        let numpy = try #require(try await pip(access).first)
        #expect(numpy.name == "numpy")
        #expect(!numpy.isReadOnly)
    }

    @Test("a pip package with untidy metadata is listed with what it needs")
    func untidyMetadata() async throws {
        let site = "~/.pyenv/versions/3.12.1/lib/python3.12/site-packages"
        let access = provider { b in
            b.addFile(at: url("~/.pyenv/versions/3.12.1/bin/python"), data: Data())
            b.addFile(
                at: url("\(site)/crlf-1.dist-info/METADATA"),
                data: Data("Name: crlf\nVersion: 1\nRequires-Dist: a\n\n# Title\r\n\r\nText\r\n".utf8)
            )
            b.addFile(
                at: url("\(site)/licence-1.dist-info/METADATA"),
                data: Data("Name: licence\nVersion: 1\nLicense: MIT\nPermission is granted\nVersion: any\n\nto all.\nRequires-Dist: b\n\nReadme\n".utf8)
            )
            b.addFile(
                at: url("\(site)/latin-1.dist-info/METADATA"),
                data: Data("Name: latin\nVersion: 1\nAuthor: Ren".utf8) + Data([0xE9]) + Data("\nRequires-Dist: c\n\n".utf8)
            )
            b.addFile(at: url("\(site)/old-1.0-py3.12.egg-info/PKG-INFO"), data: metadata("old", "1.0"))
            b.addFile(
                at: url("\(site)/old-1.0-py3.12.egg-info/requires.txt"),
                data: Data("numpy>=1\n\n[:python_version >= \"3\"]\nsix\n\n[docs]\nsphinx\n".utf8)
            )
            b.addFile(at: url("\(site)/plain-2.0.egg-info"), data: metadata("plain", "2.0"))
            b.addFile(at: url("\(site)/sphinx-8.dist-info/METADATA"), data: metadata("sphinx", "8"))
            b.addFile(at: url("\(site)/sphinx-8.dist-info/REQUESTED"), data: Data())
        }
        let found = Dictionary(uniqueKeysWithValues: try await pip(access).map { ($0.name, $0) })
        #expect(found["crlf"]?.dependencies == ["a"])
        #expect(found["licence"]?.dependencies == ["b"])
        #expect(found["licence"]?.version == "1")
        #expect(found["latin"]?.dependencies == ["c"])
        #expect(found["old"]?.dependencies == ["numpy", "six"])
        #expect(found["plain"]?.version == "2.0")
    }

    @Test("an optional extra counts only when the user didn't install that package themselves")
    func optionalExtras() async throws {
        let site = "~/.pyenv/versions/3.12.1/lib/python3.12/site-packages"
        let access = provider { b in
            b.addFile(at: url("~/.pyenv/versions/3.12.1/bin/python"), data: Data())
            b.addFile(at: url("\(site)/pandas-2.dist-info/METADATA"), data: metadata(
                "pandas", "2",
                "Requires-Dist: numpy\nRequires-Dist: pytest>=7.3.2; extra == \"test\"\nRequires-Dist: lxml ; extra == 'xml'"
            ))
            b.addFile(at: url("\(site)/pytest-8.dist-info/METADATA"), data: metadata("pytest", "8"))
            b.addFile(at: url("\(site)/pytest-8.dist-info/REQUESTED"), data: Data())
            b.addFile(at: url("\(site)/lxml-5.dist-info/METADATA"), data: metadata("lxml", "5"))
        }
        let pandas = try #require(try await pip(access).first { $0.name == "pandas" })
        #expect(pandas.dependencies == ["numpy", "lxml"])
    }

    // MARK: - uv tools

    private func addUvTool(_ name: String, to b: inout Builder, dependency: Data? = nil) {
        let root = "~/.local/share/uv/tools/\(name)"
        b.addFile(at: url("\(root)/uv-receipt.toml"), data: Data("""
        [tool]
        requirements = [{ name = "\(name)" }]
        entrypoints = [{ name = "\(name)", install-path = "/Users/demo/.local/bin/\(name)", from = "\(name)" }]
        """.utf8))
        b.addFile(at: url("\(root)/lib/python3.13/site-packages/\(name)-1.0.dist-info/METADATA"), data: metadata(name, "1.0"))
        if let dependency {
            b.addFile(at: url("\(root)/lib/python3.13/site-packages/dep-1.0.dist-info/METADATA"), data: dependency)
        }
    }

    @Test("one broken uv tool folder doesn't hide the others")
    func brokenUvTool() async throws {
        let access = provider { b in
            b.addDirectory(at: url("~/.local/share/uv/tools/black/lib"))
            b.addSymlink(at: url("~/.local/share/uv/tools/linked"), target: url("/somewhere"))
            addUvTool("ruff", to: &b, dependency: Data("no headers at all".utf8))
        }
        #expect(try await uv(access).scan().map(\.name) == ["ruff"])
    }

    @Test("removing the last uv tool empties the list; a folder that can't be read doesn't")
    func lastUvToolRemoved() async throws {
        let gone = provider { b in b.addDirectory(at: url("~/.local/share/uv/python")) }
        #expect(await uv(gone).isAvailable())
        #expect(try await uv(gone).scan().isEmpty)

        let denied = provider { b in
            b.addDirectory(at: url("~/.local/share/uv/python"))
            b.makeUnreadable(at: url("~/.local/share/uv"))
        }
        #expect(await uv(denied).isAvailable() == false)
        #expect(await uv(provider { $0.addDirectory(at: home) }).isAvailable() == false)
    }

    // MARK: - Homebrew

    @Test("a cask from before Homebrew wrote cask receipts is listed", arguments: ["json", "rb"])
    func caskWithoutReceipt(format: String) async throws {
        let cask = "/opt/homebrew/Caskroom/google-chrome"
        let access = provider { b in
            b.addDirectory(at: url("\(cask)/120.0"))
            b.addFile(
                at: url("\(cask)/.metadata/120.0/20240101120000.000/Casks/google-chrome.\(format)"),
                data: Data(#"{"token":"google-chrome","artifacts":[{"app":["Google Chrome.app"]}],"depends_on":{"formula":["libcask"],"macos":{">=":["11"]}}}"#.utf8)
            )
            b.addDirectory(at: url("/opt/homebrew/Caskroom/leftover/1.0"))
        }
        let chrome = try #require(try await brew(access).first)
        #expect(try await brew(access).count == 1)
        #expect(chrome.id == "brewCask::google-chrome")
        #expect(chrome.version == "120.0")
        #expect(chrome.installedAt == nil)
        #expect(chrome.isExplicit)
        #expect(chrome.dependencies == (format == "json" ? ["libcask"] : []))
    }

    @Test("a renamed Homebrew package isn't listed under its old name too")
    func renamedFormula() async throws {
        let access = provider { b in
            b.addFile(at: url("/opt/homebrew/Cellar/eza/1.0/INSTALL_RECEIPT.json"), data: Data("{}".utf8))
            b.addSymlink(at: url("/opt/homebrew/Cellar/exa"), target: url("/opt/homebrew/Cellar/eza"))
        }
        #expect(try await brew(access).map(\.name) == ["eza"])
    }

    @Test("what an older version or the Intel copy needs still counts as needed")
    func dependenciesOfOtherCopies() async throws {
        func receipt(_ dependency: String) -> Data {
            Data(#"{"runtime_dependencies":[{"full_name":"\#(dependency)"}]}"#.utf8)
        }
        let access = provider { b in
            b.addFile(at: url("/opt/homebrew/Cellar/tool/2.0/INSTALL_RECEIPT.json"), data: receipt("libnew"))
            b.addFile(at: url("/opt/homebrew/Cellar/tool/1.0/INSTALL_RECEIPT.json"), data: receipt("libold"))
            b.addFile(at: url("/usr/local/Cellar/tool/2.0/INSTALL_RECEIPT.json"), data: receipt("libintel"))
        }
        let tool = try #require(try await brew(access, prefixes: ["/opt/homebrew", "/usr/local"]).first)
        #expect(tool.version == "2.0")
        #expect(tool.dependencies == ["libnew", "libold", "libintel"])
    }
}
