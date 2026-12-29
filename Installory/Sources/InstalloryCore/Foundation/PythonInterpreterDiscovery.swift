import Foundation

/// A Python interpreter discovered by walking known on-disk installation roots.
public struct PythonInterpreter: Equatable, Hashable, Sendable {
    /// The interpreter executable path.
    public let executable: URL
    /// The parsed interpreter version.
    public let version: PythonVersion
    /// The installation family that owns this interpreter.
    public let kind: Kind
    /// Existing `site-packages` or `dist-packages` directories for this interpreter.
    public let sitePackages: [URL]
    /// True when this interpreter is managed by macOS or Xcode Command Line Tools.
    public let isSystem: Bool

    public init(
        executable: URL,
        version: PythonVersion,
        kind: Kind,
        sitePackages: [URL],
        isSystem: Bool
    ) {
        self.executable = executable
        self.version = version
        self.kind = kind
        self.sitePackages = sitePackages
        self.isSystem = isSystem
    }

    /// The known Python interpreter installation families.
    public enum Kind: String, Codable, Sendable {
        case system
        case commandLineTools
        case homebrew
        case pyenv
        case uv
        case conda
        case pipx
        case projectVenv
        /// The installer from python.org.
        case pythonOrg
    }

    /// A semantic Python version with major, minor, and patch components.
    public struct PythonVersion: Comparable, Codable, Hashable, Sendable {
        public let major: Int
        public let minor: Int
        public let patch: Int

        public init(major: Int, minor: Int, patch: Int) {
            self.major = major
            self.minor = minor
            self.patch = patch
        }

        /// Parses a version from strings such as `"3.12"`, `"3.11.7"`, `"Python 3.11.7"`, or `"python@3.12"`.
        /// Requires at least a major.minor pair; bare integers like `"3"` or executable names like `"python3"` return nil.
        public init?(_ string: String) {
            let components = Self.versionComponents(in: string)
            guard components.count >= 2 else { return nil }

            self.major = components[0]
            self.minor = components[1]
            self.patch = components.count >= 3 ? components[2] : 0
        }

        public static func < (lhs: PythonVersion, rhs: PythonVersion) -> Bool {
            if lhs.major != rhs.major { return lhs.major < rhs.major }
            if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
            return lhs.patch < rhs.patch
        }

        private static func versionComponents(in string: String) -> [Int] {
            var best: [Int] = []
            var current = ""

            for scalar in string.unicodeScalars {
                if CharacterSet.decimalDigits.contains(scalar) || scalar.value == 46 {
                    current.unicodeScalars.append(scalar)
                } else {
                    best = choose(best: best, candidate: current)
                    current = ""
                }
            }
            return choose(best: best, candidate: current)
        }

        private static func choose(best: [Int], candidate: String) -> [Int] {
            let parts = candidate
                .split(separator: ".")
                .compactMap { Int($0) }
            return parts.count > best.count ? parts : best
        }
    }
}

/// Reference-type, thread-safe memo cache so `discover()` runs its filesystem
/// walk at most once per `PythonInterpreterDiscovery` instance.
private final class DiscoveryCache: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PythonInterpreter]?
    var value: [PythonInterpreter]? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

/// Discovers Python interpreters by walking known filesystem locations,
/// including `$PYENV_ROOT` when configured.
///
/// Discovery never invokes Python or `pip`; all filesystem operations go
/// through the injected `DirectoryAccessProvider`.
public struct PythonInterpreterDiscovery: Sendable {
    private let directoryAccess: any DirectoryAccessProvider
    private let homeDirectory: URL
    private let environment: PackageManagerEnvironment
    private let cache = DiscoveryCache()
    private let denials = PermissionDenialRecorder()

    public init(
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        homeDirectory: URL = UserHome.directory,
        environment: PackageManagerEnvironment = .current,
        projectVenvRoots: [URL] = []
    ) {
        self.directoryAccess = directoryAccess
        self.homeDirectory = homeDirectory
        self.environment = environment
        self._projectVenvRoots = projectVenvRoots
    }

    /// Returns all discovered interpreters, memoized for the lifetime of this
    /// discovery instance.
    ///
    /// A single scan reuses one `PythonInterpreterDiscovery` for both
    /// `isAvailable()` and `scan()`, so without memoization the (filesystem-heavy)
    /// walk runs multiple times per scan. The cache is shared across struct copies
    /// because it's a reference type, and a fresh discovery is created per scan, so
    /// results stay current run-to-run.
    public func discover() -> [PythonInterpreter] {
        guard !Task.isCancelled else { return [] }
        if let cached = cache.value { return cached }
        let result = computeDiscover()
        // Never memoize a partial walk abandoned by a scanner timeout.
        guard !Task.isCancelled else { return [] }
        cache.value = result
        return result
    }

    /// True when a folder discovery looked in refused read permission, so an
    /// empty or short interpreter list may be incomplete rather than real.
    public var sawPermissionDenial: Bool { denials.sawDenial }

    private func computeDiscover() -> [PythonInterpreter] {
        var candidates: [Candidate] = []
        let candidateGroups: [() -> [Candidate]] = [
            systemCandidates,
            commandLineToolsCandidates,
            pythonOrgCandidates,
            homebrewCandidates,
            pyenvCandidates,
            versionManagerCandidates,
            uvCandidates,
            condaCandidates,
            pipxCandidates,
            projectVenvCandidates,
        ]
        for candidateGroup in candidateGroups {
            guard !Task.isCancelled else { return [] }
            candidates.append(contentsOf: candidateGroup())
        }

        var seen: Set<String> = []
        var interpreters: [PythonInterpreter] = []
        for candidate in candidates {
            guard !Task.isCancelled else { return [] }
            let identity: String
            if isVirtualEnvironment(candidate.installRoot) {
                // Its `python` is a link to the Python it was made from, so the
                // folder, not the program, tells environments apart. The base
                // may also be out of reach, which doesn't matter for listing.
                identity = "env:" + directoryAccess.resolvingSymlinks(at: candidate.installRoot).path
            } else {
                guard directoryAccess.fileExists(at: candidate.executable) else { continue }
                identity = directoryAccess.resolvingSymlinks(at: candidate.executable).path
            }
            guard seen.insert(identity).inserted else { continue }
            if let interpreter = makeInterpreter(from: candidate) {
                interpreters.append(interpreter)
            }
        }
        return interpreters.sorted { $0.executable.path < $1.executable.path }
    }

    // MARK: - Candidate enumeration

    private func systemCandidates() -> [Candidate] {
        [Candidate(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            kind: .system,
            installRoot: URL(fileURLWithPath: "/usr"),
            versionHint: "python3"
        )]
    }

    private func commandLineToolsCandidates() -> [Candidate] {
        let executable = URL(fileURLWithPath: "/Library/Developer/CommandLineTools/usr/bin/python3")
        return [Candidate(
            executable: executable,
            kind: .commandLineTools,
            installRoot: URL(fileURLWithPath: "/Library/Developer/CommandLineTools/usr"),
            versionHint: "python3"
        )]
    }

    /// The python.org installer keeps each version in a shared framework. It
    /// also links them from `/usr/local/bin`, so this comes before Homebrew.
    /// Few people have it, so not being allowed to look isn't worth reporting.
    private func pythonOrgCandidates() -> [Candidate] {
        let versions = URL(fileURLWithPath: "/Library/Frameworks/Python.framework/Versions")
        return realFoldersFirst(directoryAccess.directoryContentsOrEmpty(at: versions)).compactMap { versionRoot in
            guard let executable = pythonExecutables(in: versionRoot.appendingPathComponent("bin"))
                .min(by: Self.mostSpecificFirst) else { return nil }
            return Candidate(
                executable: executable,
                kind: .pythonOrg,
                installRoot: versionRoot,
                versionHint: versionRoot.lastPathComponent
            )
        }
    }

    private func homebrewCandidates() -> [Candidate] {
        let prefixes = [
            URL(fileURLWithPath: "/opt/homebrew"),
            URL(fileURLWithPath: "/usr/local"),
        ]
        return prefixes.flatMap { prefix in
            homebrewOptCandidates(prefix: prefix)
                + homebrewCellarCandidates(prefix: prefix)
                + homebrewBinCandidates(prefix: prefix)
        }
    }

    private func homebrewOptCandidates(prefix: URL) -> [Candidate] {
        let opt = prefix.appendingPathComponent("opt")
        return cancellableDirectoryContents(at: opt)
            .filter { $0.lastPathComponent.hasPrefix("python@") }
            .sorted(by: Self.mostSpecificFirst)
            .flatMap { pythonRoot -> [Candidate] in
                guard !Task.isCancelled else { return [] }
                let bin = pythonRoot.appendingPathComponent("bin")
                return pythonExecutables(in: bin).sorted(by: Self.mostSpecificFirst).map {
                    Candidate(
                        executable: $0,
                        kind: .homebrew,
                        installRoot: pythonRoot,
                        versionHint: pythonRoot.lastPathComponent,
                        sharedRoot: prefix
                    )
                }
            }
    }

    private func homebrewCellarCandidates(prefix: URL) -> [Candidate] {
        let cellar = prefix.appendingPathComponent("Cellar")
        return cancellableDirectoryContents(at: cellar)
            .filter { $0.lastPathComponent.hasPrefix("python@") }
            .flatMap { formula -> [Candidate] in
                guard !Task.isCancelled else { return [] }
                return cancellableDirectoryContents(at: formula).sorted(by: Self.mostSpecificFirst).flatMap { versionRoot -> [Candidate] in
                    guard !Task.isCancelled else { return [] }
                    let bin = versionRoot.appendingPathComponent("bin")
                    return pythonExecutables(in: bin).sorted(by: Self.mostSpecificFirst).map {
                        Candidate(
                            executable: $0,
                            kind: .homebrew,
                            installRoot: versionRoot,
                            versionHint: versionRoot.lastPathComponent
                        )
                    }
                }
            }
    }

    private func homebrewBinCandidates(prefix: URL) -> [Candidate] {
        let bin = prefix.appendingPathComponent("bin")
        return pythonExecutables(in: bin).sorted(by: Self.mostSpecificFirst).map {
            Candidate(
                executable: $0,
                kind: .homebrew,
                installRoot: prefix,
                versionHint: $0.lastPathComponent
            )
        }
    }

    private func pyenvCandidates() -> [Candidate] {
        let pyenvRoot = environment.pyenvRoot(
            fallback: homeDirectory.appendingPathComponent(".pyenv")
        )
        let versions = pyenvRoot
            .appendingPathComponent("versions")

        return versionFolders(in: versions).compactMap { versionRoot in
            guard !Task.isCancelled else { return nil }
            return Candidate(
                executable: versionRoot.appendingPathComponent("bin/python"),
                kind: .pyenv,
                installRoot: versionRoot,
                versionHint: versionRoot.lastPathComponent
            )
        }
    }

    /// asdf and mise keep one Python per version folder, laid out like pyenv's.
    private func versionManagerCandidates() -> [Candidate] {
        [".asdf/installs/python", ".local/share/mise/installs/python"].flatMap { path in
            versionFolders(in: homeDirectory.appendingPathComponent(path))
                .map { versionRoot in
                    Candidate(
                        executable: versionRoot.appendingPathComponent("bin/python"),
                        kind: .pyenv,
                        installRoot: versionRoot,
                        versionHint: versionRoot.lastPathComponent
                    )
                }
        }
    }

    /// uv installs interpreters under `~/.local/share/uv/python/<id>/`. Each
    /// `<id>` directory contains a `bin/python3.<minor>` executable. We accept
    /// either `bin/python3` or `bin/python3.<minor>`.
    private func uvCandidates() -> [Candidate] {
        let root = environment.uvPythonInstallDirectory(
            fallback: homeDirectory.appendingPathComponent(".local/share/uv/python")
        )
        return versionFolders(in: root).flatMap { versionRoot -> [Candidate] in
            guard !Task.isCancelled else { return [] }
            let bin = versionRoot.appendingPathComponent("bin")
            return pythonExecutables(in: bin).sorted(by: Self.mostSpecificFirst).map {
                Candidate(
                    executable: $0,
                    kind: .uv,
                    installRoot: versionRoot,
                    versionHint: versionRoot.lastPathComponent
                )
            }
        }
    }

    private func condaCandidates() -> [Candidate] {
        []
    }

    private func pipxCandidates() -> [Candidate] {
        []
    }

    /// Project venvs in additional roots provided by the host app (typically
    /// directories the user granted read access to). For each root we check the
    /// root itself and its immediate children for `.venv/bin/python(3)` and
    /// `venv/bin/python(3)`. Going deeper would force-walk the filesystem under
    /// every granted directory, which is too expensive.
    private func projectVenvCandidates() -> [Candidate] {
        var candidates: [Candidate] = []
        var seenProjectDirectories: Set<String> = []

        let links = PersonalFolderLinkCheck(home: homeDirectory, directoryAccess: directoryAccess)

        for root in projectVenvRoots
            .map(\.standardizedFileURL)
            .sorted(by: { $0.path < $1.path }) {
            guard !Task.isCancelled else { return [] }
            let resolvedRoot = directoryAccess
                .resolvingSymlinks(at: root)
                .standardizedFileURL
            // Personal folders (Documents, Desktop, Pictures, Library, …) are
            // never opened, directly or through a link, unless the user chose
            // that very folder.
            let personalRoot = links.personalFolder(containing: root)
            let personalResolvedRoot = links.personalFolder(containing: resolvedRoot)
            func staysOutOfPersonalFolders(_ resolved: URL) -> Bool {
                let folder = links.personalFolder(containing: resolved)
                return folder == nil || folder == personalResolvedRoot
            }
            var projectDirectories: [URL] = []
            for listed in [root] + cancellableDirectoryContents(at: root) {
                let child: URL = listed.standardizedFileURL
                guard isSameOrImmediateChild(child, of: root) else { continue }
                let folder = links.personalFolder(containing: child)
                if folder == nil || folder == personalRoot { projectDirectories.append(child) }
            }
            projectDirectories.sort { $0.path < $1.path }

            for projectDirectory in projectDirectories {
                guard !Task.isCancelled else { return [] }
                let resolvedProject = directoryAccess
                    .resolvingSymlinks(at: projectDirectory)
                    .standardizedFileURL
                guard isContained(resolvedProject, in: resolvedRoot),
                      staysOutOfPersonalFolders(resolvedProject),
                      seenProjectDirectories.insert(resolvedProject.path).inserted else {
                    continue
                }

                let venvCandidates = [
                    projectDirectory.appendingPathComponent(".venv"),
                    projectDirectory.appendingPathComponent("venv"),
                ]
                for venv in venvCandidates {
                    guard !Task.isCancelled else { return [] }
                    let resolvedVenv = directoryAccess
                        .resolvingSymlinks(at: venv)
                        .standardizedFileURL
                    guard isContained(resolvedVenv, in: resolvedRoot),
                          staysOutOfPersonalFolders(resolvedVenv) else { continue }
                    let isEnvironment = isVirtualEnvironment(venv)

                    let bin = venv.appendingPathComponent("bin")
                    for executable in pythonExecutables(in: bin)
                        .sorted(by: { $0.path < $1.path }) {
                        guard !Task.isCancelled else { return [] }
                        let resolvedExecutable = directoryAccess
                            .resolvingSymlinks(at: executable)
                            .standardizedFileURL
                        // A real environment's Python is a link to the Python
                        // it was made from, normally outside this folder. It is
                        // never opened; only the environment's packages are.
                        guard isEnvironment || isContained(resolvedExecutable, in: resolvedRoot) else {
                            continue
                        }
                        candidates.append(Candidate(
                            executable: executable,
                            kind: .projectVenv,
                            installRoot: venv,
                            versionHint: executable.lastPathComponent
                        ))
                    }
                }
            }
        }
        return candidates
    }

    /// Extra roots to look under for project venvs. Defaults to none; the app
    /// layer injects this from the user's granted directories.
    private var projectVenvRoots: [URL] { _projectVenvRoots }
    private let _projectVenvRoots: [URL]

    // MARK: - Interpreter construction

    private func makeInterpreter(from candidate: Candidate) -> PythonInterpreter? {
        guard let version = inferVersion(from: candidate) else { return nil }

        let lib = "lib/python\(version.major).\(version.minor)"
        var roots = [candidate.installRoot]
        if let sharedRoot = candidate.sharedRoot, sharedRoot != candidate.installRoot {
            roots.append(sharedRoot)
        }
        let resolvedInstallRoot = directoryAccess.resolvingSymlinks(at: candidate.installRoot)
        let sitePackages = roots
            .flatMap { root in
                ["site-packages", "dist-packages"].map {
                    root.appendingPathComponent(lib).appendingPathComponent($0)
                }
            }
            .filter { directoryAccess.fileExists(at: $0) }
            .filter {
                candidate.kind != .projectVenv
                    || isContained(directoryAccess.resolvingSymlinks(at: $0), in: resolvedInstallRoot)
            }

        return PythonInterpreter(
            executable: candidate.executable,
            version: version,
            kind: candidate.kind,
            sitePackages: sitePackages,
            isSystem: isSystem(candidate.executable, kind: candidate.kind)
        )
    }

    private func inferVersion(from candidate: Candidate) -> PythonInterpreter.PythonVersion? {
        let hinted = PythonInterpreter.PythonVersion(candidate.versionHint)
        let lib = candidate.installRoot.appendingPathComponent("lib")
        if let hinted, directoryAccess.fileExists(
            at: lib.appendingPathComponent("python\(hinted.major).\(hinted.minor)")
        ) {
            return hinted
        }

        // The folder name can hold another number (`miniconda3-3.12-24.9.2-0`,
        // or an environment called `site-2.0`), so go by what is in `lib`.
        // conda adds a `python3.1` link beside `python3.12`: take the highest.
        let installed = cancellableDirectoryContents(at: lib)
            .filter { $0.lastPathComponent.hasPrefix("python") }
            .compactMap { PythonInterpreter.PythonVersion($0.lastPathComponent) }
            .max()
        guard !Task.isCancelled else { return nil }
        return installed ?? hinted
    }

    private func isSystem(_ executable: URL, kind: PythonInterpreter.Kind) -> Bool {
        kind == .system
            || kind == .commandLineTools
            || executable.path.hasPrefix("/usr/bin")
            || executable.path.contains("CommandLineTools")
    }

    // MARK: - Filesystem helpers

    /// Every virtual environment has this file at its top.
    private func isVirtualEnvironment(_ root: URL) -> Bool {
        directoryAccess.fileExists(at: root.appendingPathComponent("pyvenv.cfg"))
    }

    /// Orders names that lead to the same Python so that `python3.13` comes
    /// before `python3`. The first becomes part of each package's identity, so
    /// it mustn't depend on the order the file system lists them in.
    private static func mostSpecificFirst(_ lhs: URL, _ rhs: URL) -> Bool {
        let left = lhs.lastPathComponent
        let right = rhs.lastPathComponent
        return left.count == right.count ? left < right : left.count > right.count
    }

    /// A version manager's folders, one per Python. Links that lead into a
    /// personal folder are left alone: `~/.pyenv/versions/web` can be a link to
    /// an environment in Documents.
    private func versionFolders(in root: URL) -> [URL] {
        let links = PersonalFolderLinkCheck(home: homeDirectory, directoryAccess: directoryAccess)
        guard !links.leadsIntoPersonalFolder(root) else { return [] }
        return realFoldersFirst(
            cancellableDirectoryContents(at: root).filter { !links.leadsIntoPersonalFolder($0) }
        )
    }

    /// Sorts version folders with links (`3.13` to `3.13.5`) after real ones,
    /// so the real folder is the one that names the packages.
    private func realFoldersFirst(_ folders: [URL]) -> [URL] {
        let sorted = folders.sorted(by: { $0.path < $1.path })
        let links = Set(sorted.filter {
            (try? directoryAccess.metadata(at: $0))?.kind == .symbolicLink
        }.map(\.path))
        return sorted.filter { !links.contains($0.path) } + sorted.filter { links.contains($0.path) }
    }

    private func cancellableDirectoryContents(at url: URL) -> [URL] {
        guard !Task.isCancelled else { return [] }
        return denials.contents(of: url, using: directoryAccess)
    }

    private func pythonExecutables(in bin: URL) -> [URL] {
        guard !Task.isCancelled else { return [] }
        return cancellableDirectoryContents(at: bin)
            .filter { child in
                guard !Task.isCancelled else { return false }
                let name = child.lastPathComponent
                if name == "python" || name == "python3" { return true }
                guard name.hasPrefix("python3.") else { return false }
                let suffix = name.dropFirst("python3.".count)
                return !suffix.isEmpty && suffix.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains)
            }
            // Keep the path that was asked for: a listing may give back the
            // folder a link leads to, which changes with every Homebrew update.
            .map { bin.appendingPathComponent($0.lastPathComponent) }
    }

    private func isSameOrImmediateChild(_ candidate: URL, of root: URL) -> Bool {
        let rootComponents = root.standardizedFileURL.pathComponents
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        guard candidateComponents.count == rootComponents.count
                || candidateComponents.count == rootComponents.count + 1 else {
            return false
        }
        return zip(rootComponents, candidateComponents).allSatisfy { pair in
            pair.0 == pair.1
        }
    }

    private func isContained(_ candidate: URL, in root: URL) -> Bool {
        let rootComponents = root.standardizedFileURL.pathComponents
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        guard rootComponents.count <= candidateComponents.count else { return false }
        return zip(rootComponents, candidateComponents).allSatisfy { pair in
            pair.0 == pair.1
        }
    }
}

private struct Candidate: Sendable {
    let executable: URL
    let kind: PythonInterpreter.Kind
    let installRoot: URL
    let versionHint: String
    /// Homebrew only: the prefix, whose `lib/python3.x/site-packages` holds
    /// everything but pip itself. Not set for old versions left in the Cellar.
    var sharedRoot: URL?
}
