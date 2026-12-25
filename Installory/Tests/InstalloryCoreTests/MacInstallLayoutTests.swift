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
}
