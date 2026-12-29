import Foundation

/// Parses a command line and identifies package-install operations within it.
///
/// Each detected install yields a `(name, manager)` tuple. A command can yield
/// multiple tuples when it installs several packages or contains multiple shell
/// invocations joined by a control operator.
public struct InstallCommandDetector: Sendable {
    public init() {}

    /// Returns every `(packageName, manager)` pair encoded in `command`.
    ///
    /// This is deliberately a conservative recognizer, not a complete shell parser.
    /// It never expands variables or substitutions, so a package named by one is
    /// not reported. Text inside a heredoc or a quoted argument is not a command.
    public func detect(_ command: String) -> [(name: String, manager: PackageManager)] {
        detectInstallations(command).map { ($0.name, $0.manager) }
    }

    /// Returns detections with scope information when the invocation itself
    /// identifies a Python environment. Kept internal so the public detector API
    /// remains source-compatible while provenance can avoid cross-scope matches.
    ///
    /// Each detection carries only its own install invocation, so callers never
    /// have to keep the rest of the command line (which can hold passwords).
    func detectInstallations(_ command: String) -> [DetectedInstall] {
        detectInstallations(command, depth: 0)
    }

    private func detectInstallations(_ command: String, depth: Int) -> [DetectedInstall] {
        guard depth < 3, let invocations = ShellCommandSplitter.split(command) else { return [] }
        var results: [DetectedInstall] = []
        // `source .venv/bin/activate` changes where every later pip command installs.
        var activeEnvironment: InstallQualifierHint?
        for (index, invocation) in invocations.enumerated() {
            let firstOfThisCommand = results.count
            defer {
                if index < invocations.count - 1 {
                    for found in firstOfThisCommand..<results.count { results[found].isFollowed = true }
                }
            }
            let tokens = droppingPrefixes(invocation)
            guard let first = tokens.first, !first.isDynamic else { continue }
            switch baseName(first.text) {
            case "source", ".":
                if tokens.count >= 2 { activeEnvironment = activation(tokens[1]) ?? activeEnvironment }
            case "deactivate":
                activeEnvironment = nil
            case "bash", "sh", "zsh", "dash":
                // `sh -c 'brew install jq'`: the script is a literal argument.
                if let flag = tokens.dropFirst().firstIndex(where: {
                    $0.text.hasPrefix("-") && !$0.text.hasPrefix("--") && $0.text.contains("c")
                }), flag + 1 < tokens.count, !tokens[flag + 1].isDynamic {
                    results += detectInstallations(tokens[flag + 1].text, depth: depth + 1)
                }
            default:
                results += detectInvocation(tokens, activeEnvironment: activeEnvironment)
            }
        }
        return results
    }

    /// The environment folder named by an activate script, e.g. `.venv`.
    private func activation(_ token: ShellToken) -> InstallQualifierHint? {
        let name = baseName(token.text)
        guard name == "activate" || name.hasPrefix("activate.") else { return nil }
        // A path built from a variable is a real environment we can't name.
        guard !token.isDynamic else { return .environment("\u{0}") }
        let parts = token.text.split(separator: "/", omittingEmptySubsequences: false).dropLast(2)
        return .environment(parts.joined(separator: "/"))
    }

    /// Removes words that come before the real command: `sudo`, `env`,
    /// `NAME=value`, `then` and so on.
    private func droppingPrefixes(_ invocation: [ShellToken]) -> [ShellToken] {
        var tokens = invocation[...]
        while let first = tokens.first {
            let word = first.text
            if isAssignment(word) || shellKeywords.contains(word) {
                tokens = tokens.dropFirst()
                continue
            }
            guard !first.isDynamic, let valueOptions = wrapperCommands[baseName(word)] else { break }
            var rest = tokens.dropFirst()
            while let option = rest.first, option.text.hasPrefix("-") {
                // `command -v brew` only asks where brew is.
                if baseName(word) == "command", option.text.lowercased() == "-v" { return [] }
                rest = rest.dropFirst()
                if valueOptions.contains(option.text) { rest = rest.dropFirst() }
            }
            if word == "timeout" { rest = rest.dropFirst() }
            tokens = rest
        }
        return Array(tokens)
    }

    private func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        let name = word[..<equals]
        return name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
            && name.first?.isNumber == false
    }

    private func detectInvocation(
        _ tokens: [ShellToken],
        activeEnvironment: InstallQualifierHint?
    ) -> [DetectedInstall] {
        let program = tokens[0].text
        let executable = baseName(program)
        var arguments = Array(tokens.dropFirst())
        let options = Set(arguments.prefix { $0.text != "--" }.map(\.text))

        // Help and dry runs install nothing.
        guard options.isDisjoint(with: ["--dry-run", "--dry-run=true", "--help", "-h"]) else { return [] }

        var manager: PackageManager
        var hint: InstallQualifierHint?
        var uvPip = false

        /// Drops leading options and the expected subcommand, or fails.
        func takeVerb(_ verbs: Set<String>, manager: PackageManager) -> Bool {
            var index = 0
            while index < arguments.count, arguments[index].text.hasPrefix("-") {
                let option = arguments[index].text
                index += (!option.contains("=") && valueOptions(for: manager).contains(option)) ? 2 : 1
            }
            guard index < arguments.count, !arguments[index].isDynamic,
                  verbs.contains(arguments[index].text) else { return false }
            arguments = Array(arguments[..<index] + arguments[(index + 1)...])
            return true
        }

        switch executable {
        case "brew":
            guard !options.contains("-n") else { return [] }
            let isCask = options.contains("--cask") || options.contains("--casks")
            manager = isCask ? .brewCask : .brew
            if takeVerb(["cask"], manager: manager) { manager = .brewCask }
            guard takeVerb(["install", "reinstall"], manager: manager) else { return [] }
        case let name where isVersionedName(name, prefix: "pip"):
            manager = .pip
            guard takeVerb(["install"], manager: manager) else { return [] }
            hint = environment(ofProgram: program) ?? activeEnvironment
            if hint == nil, name.contains(".") {
                hint = .executableName("python" + name.dropFirst("pip".count))
            }
        case let name where isVersionedName(name, prefix: "python"):
            manager = .pip
            guard arguments.count >= 3, arguments[0].text == "-m", arguments[1].text == "pip" else { return [] }
            arguments.removeFirst(2)
            guard takeVerb(["install"], manager: manager) else { return [] }
            hint = pythonQualifierHint(for: program, name: name) ?? activeEnvironment
        case "uv":
            if takeVerb(["pip"], manager: .uv) {
                manager = .pip
                uvPip = true
                guard takeVerb(["install"], manager: .uv) else { return [] }
                // Without --system, uv installs into the project's .venv.
                hint = activeEnvironment ?? .environment(".venv")
                if options.contains("--system") { hint = nil }
                if let flag = arguments.firstIndex(where: { $0.text == "--python" || $0.text == "-p" }),
                   flag + 1 < arguments.count {
                    let target = arguments[flag + 1].text
                    hint = target.hasPrefix("/") ? .exactPath(target) : nil
                }
            } else {
                manager = .uv
                guard takeVerb(["tool"], manager: .uv), takeVerb(["install"], manager: .uv) else { return [] }
            }
        case "pipx":
            manager = .pipx
            guard takeVerb(["install"], manager: manager) else { return [] }
        case "npm":
            manager = .npm
            guard hasNpmGlobalOption(in: arguments.map(\.text)),
                  takeVerb(["install", "i", "add", "in"], manager: manager) else { return [] }
        case "yarn":
            manager = .npm
            guard takeVerb(["global"], manager: manager), takeVerb(["add"], manager: manager) else { return [] }
        case "cargo":
            manager = .cargo
            if arguments.first?.text.hasPrefix("+") == true { arguments.removeFirst() }
            guard takeVerb(["install", "binstall"], manager: manager) else { return [] }
        case "cargo-binstall":
            manager = .cargo
        case "gem":
            manager = .gem
            guard takeVerb(["install", "i"], manager: manager) else { return [] }
        case "mas":
            manager = .mas
            guard takeVerb(["install"], manager: manager) else { return [] }
        default:
            return []
        }
        guard !installsElsewhere(arguments, manager: manager) else { return [] }

        let command = ShellToken.commandText(tokens)
        return extractPackages(from: arguments, manager: manager, valueOptions: valueOptions(for: uvPip ? .uv : manager))
            .map { DetectedInstall(name: $0, manager: manager, qualifierHint: hint, command: command) }
    }

    // MARK: - Invocation helpers

    private func baseName(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? path
    }

    /// `pip`, `pip3`, `pip3.12`, `python`, `python3.12`, but not `pip-compile`
    /// or `python3.12-config`.
    private func isVersionedName(_ name: String, prefix: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let suffix = name.dropFirst(prefix.count)
        guard !suffix.isEmpty else { return true }
        guard suffix.first.map(isASCIIDigit) == true,
              suffix.last.map(isASCIIDigit) == true else { return false }
        return suffix.allSatisfy { isASCIIDigit($0) || $0 == "." }
            && !suffix.contains("..")
    }

    /// Absolute paths identify one exact interpreter, and a relative path the
    /// environment it sits in. A name with a minor version (`python3.12`)
    /// identifies only that version. `python` and `python3` say nothing about
    /// the version and therefore remain unqualified evidence.
    private func pythonQualifierHint(for program: String, name: String) -> InstallQualifierHint? {
        if program.hasPrefix("/") { return .exactPath(program) }
        if let environment = environment(ofProgram: program) { return environment }
        return name.contains(".") ? .executableName(name) : nil
    }

    /// `.venv/bin/pip` → `.venv`; nil when the program isn't in a `bin` folder.
    private func environment(ofProgram program: String) -> InstallQualifierHint? {
        let parts = program.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[parts.count - 2] == "bin" else { return nil }
        return .environment(parts.dropLast(2).joined(separator: "/"))
    }

    private func hasNpmGlobalOption(in args: [String]) -> Bool {
        for (index, token) in args.enumerated() {
            if token == "--" { return false }
            if token == "-g" || token == "--global" || token == "--location=global" { return true }
            if token == "--location", args.indices.contains(index + 1), args[index + 1] == "global" { return true }
        }
        return false
    }

    /// Installs sent to a folder of the caller's choice (`pip --target ./vendor`,
    /// `npm -g --prefix ./x`) don't touch the packages Installory lists.
    private func installsElsewhere(_ arguments: [ShellToken], manager: PackageManager) -> Bool {
        let folderOptions: [String]
        switch manager {
        case .pip: folderOptions = ["-t", "--target", "--prefix", "--root"]
        case .npm: folderOptions = ["--prefix"]
        case .cargo: folderOptions = ["--root"]
        case .gem: folderOptions = ["-i", "--install-dir"]
        default: return false
        }
        for (index, argument) in arguments.enumerated() {
            for option in folderOptions {
                var folder: ShellToken?
                if argument.text == option, index + 1 < arguments.count {
                    folder = arguments[index + 1]
                } else if argument.text.hasPrefix(option + "=") {
                    folder = ShellToken(
                        text: String(argument.text.dropFirst(option.count + 1)),
                        isDynamic: argument.isDynamic
                    )
                }
                guard let folder else { continue }
                if manager == .pip { return true }
                // `--prefix ~/.npm-global` is still a personal global install.
                if !folder.isDynamic, !folder.text.hasPrefix("/"), !folder.text.hasPrefix("~") { return true }
            }
        }
        return false
    }

    // MARK: - Package extraction

    private func extractPackages(
        from arguments: [ShellToken],
        manager: PackageManager,
        valueOptions: Set<String>
    ) -> [String] {
        var results: [String] = []
        var skipNext = false

        for argument in arguments {
            let token = argument.text
            if skipNext {
                skipNext = false
                continue
            }
            if token.hasPrefix("-") {
                if !token.contains("="), valueOptions.contains(token) {
                    skipNext = true
                }
                continue
            }
            // `$PACKAGE` or `$(…)`: the name isn't known.
            if argument.isDynamic { continue }
            if token.hasSuffix("requirements.txt") { continue }
            if token.contains("/"), !isSupportedQualifiedName(token, manager: manager) {
                continue
            }
            if token.hasSuffix(".whl") || token.hasSuffix(".tar.gz") { continue }

            let name = cleaned(token, manager: manager)
            guard let first = name.first, first == "@" || isASCIIAlphanumeric(first),
                  name.allSatisfy({ isASCIIAlphanumeric($0) || "@/._+-".contains($0) }) else {
                continue
            }
            results.append(name)
            // A persistent uv tool environment has exactly one primary target.
            // Receipt options may name additional dependencies, but those are
            // not independently-managed tool rows.
            if manager == .uv { break }
        }

        return results
    }

    /// Options used by supported install commands whose value occupies the next
    /// token. Keeping this explicit prevents values from becoming fake packages.
    private func valueOptions(for manager: PackageManager) -> Set<String> {
        switch manager {
        case .brew, .brewCask:
            return ["--appdir", "--bottle-arch", "--cc", "--fontdir", "--language"]
        case .pip:
            return [
                "-c", "-C", "-e", "-f", "-i", "-r", "-t", "--abi", "--cache-dir", "--cert",
                "--client-cert", "--config-settings", "--constraint", "--editable",
                "--exists-action", "--extra-index-url", "--find-links", "--global-option",
                "--implementation", "--index-url", "--keyring-provider", "--log", "--no-binary",
                "--only-binary", "--platform", "--prefix", "--progress-bar", "--proxy", "--python",
                "--python-version", "--report", "--requirement", "--retries", "--root",
                "--root-user-action", "--src", "--target", "--timeout", "--trusted-host",
                "--upgrade-strategy", "--use-deprecated", "--use-feature",
            ]
        case .pipx:
            return ["-i", "--index-url", "--pip-args", "--preinstall", "--python", "--suffix"]
        case .uv:
            return [
                "-b", "-c", "-C", "-e", "-f", "-i", "-p", "-P", "-r", "-w", "--allow-insecure-host",
                "--build-constraint", "--cache-dir", "--color", "--config-file", "--config-setting",
                "--constraint", "--default-index", "--directory", "--editable", "--exclude-newer",
                "--extra", "--extra-index-url", "--find-links", "--fork-strategy", "--from",
                "--index", "--index-strategy", "--index-url", "--keyring-provider", "--link-mode",
                "--no-binary", "--no-binary-package", "--no-build-package",
                "--no-build-isolation-package", "--only-binary", "--override", "--prefix",
                "--prerelease", "--project", "--python", "--python-platform", "--python-preference",
                "--python-version", "--refresh-package", "--reinstall-package", "--requirement",
                "--resolution", "--target", "--upgrade-package", "--with", "--with-editable",
                "--with-executables-from", "--with-requirements",
            ]
        case .npm:
            return [
                "-w", "--cache", "--include", "--location", "--loglevel", "--omit", "--prefix",
                "--registry", "--tag", "--userconfig", "--workspace",
            ]
        case .cargo:
            return [
                "-F", "-j", "-Z", "--bin", "--branch", "--color", "--config", "--example",
                "--features", "--git", "--index", "--jobs", "--message-format", "--path",
                "--profile", "--registry", "--rev", "--root", "--tag", "--target",
                "--target-dir", "--version",
            ]
        case .gem:
            return [
                "-i", "-n", "-P", "-s", "-v", "--bindir", "--install-dir", "--platform",
                "--source", "--trust-policy", "--version",
            ]
        case .mas, .agentSkill, .agentCli, .editorExtension:
            return []
        }
    }

    /// Strips Python extras and version specifiers from a package token.
    private func cleaned(_ token: String, manager: PackageManager) -> String {
        var name = token
        if manager == .brew || manager == .brewCask, name.contains("/") {
            name = name.split(separator: "/").last.map(String.init) ?? name
        }
        if manager == .npm {
            let versionSearchStart: String.Index
            if name.hasPrefix("@"), let slash = name.firstIndex(of: "/") {
                versionSearchStart = name.index(after: slash)
            } else {
                versionSearchStart = name.startIndex
            }
            if let versionSeparator = name[versionSearchStart...].firstIndex(of: "@") {
                name = String(name[..<versionSeparator])
            }
        } else if manager == .uv || manager == .cargo, let versionSeparator = name.firstIndex(of: "@") {
            name = String(name[..<versionSeparator])
        }
        if manager == .gem, let versionSeparator = name.firstIndex(of: ":") {
            name = String(name[..<versionSeparator])
        }
        if let idx = name.firstIndex(of: "[") {
            name = String(name[..<idx])
        }
        if let idx = name.firstIndex(where: { "=!><~".contains($0) }) {
            name = String(name[..<idx])
        }
        return name
    }

    /// The only slash-bearing package targets this detector accepts are
    /// manager-defined names, never filesystem paths.
    private func isSupportedQualifiedName(
        _ token: String,
        manager: PackageManager
    ) -> Bool {
        let components = token.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return false
        }
        switch manager {
        case .brew, .brewCask:
            return components.count == 3 && !token.hasPrefix("/")
        case .npm:
            return components.count == 2 && token.hasPrefix("@")
        default:
            return false
        }
    }
}

struct DetectedInstall: Sendable, Equatable {
    let name: String
    let manager: PackageManager
    let qualifierHint: InstallQualifierHint?
    /// Only the install invocation itself, e.g. `brew install jq` out of
    /// `TOKEN=… curl … && brew install jq`. Not yet redacted.
    let command: String
    /// True when more commands come after it on the same line, so an error at
    /// the end of the line may not be about the install.
    var isFollowed = false
}

enum InstallQualifierHint: Sendable, Hashable, Codable {
    /// The command names an absolute interpreter path.
    case exactPath(String)
    /// The command names a versioned interpreter executable without an absolute path.
    case executableName(String)
    /// The command installs into this environment folder, which may be
    /// relative (`.venv`) because the working directory isn't always known.
    case environment(String)
}

private let shellKeywords: Set<String> = ["then", "do", "else", "if", "elif", "while", "until", "!", "{"]

/// Commands that run the command after them, with their options that take a value.
private let wrapperCommands: [String: Set<String>] = [
    "sudo": ["-u", "-g", "-p", "-h", "-C", "-T", "-U"],
    "doas": ["-u", "-C"],
    "env": ["-u", "-S", "-C", "-P"],
    "nice": ["-n"],
    "timeout": ["-k", "-s"],
    "caffeinate": ["-t", "-w"],
    "arch": ["-d", "-e"],
    "time": [], "command": [], "builtin": [], "exec": [], "nohup": [], "noglob": [],
]

private func isASCIIDigit(_ character: Character) -> Bool {
    character.asciiValue.map { (48...57).contains($0) } == true
}

private func isASCIIAlphanumeric(_ character: Character) -> Bool {
    character.isASCII && (character.isLetter || character.isNumber)
}
