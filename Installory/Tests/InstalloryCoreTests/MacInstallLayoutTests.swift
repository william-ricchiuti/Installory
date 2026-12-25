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
}
