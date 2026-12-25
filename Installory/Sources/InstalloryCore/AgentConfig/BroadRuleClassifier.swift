import Foundation

/// Decides whether a Claude Code allow rule lets the agent do nearly anything
/// with a risky program, and says why in plain words.
///
/// Matching follows code.claude.com/docs/en/permissions (checked 2026-12-25):
/// everything before the first `*` is fixed text and `*` matches any text,
/// spaces included, so `Bash(rm -rf *)` is as open as `Bash(rm *)`.
enum BroadRuleClassifier {
    private static let anyCommand = "That lets the agent run any terminal command without asking — including deleting files or sending data off your Mac."
    private static let anyShell = "That lets the agent run any shell script without asking, which is the same as allowing every command."
    private static let runner = "That lets the agent run any program through it without asking, including ones it downloads first."

    static func explanation(for rawRule: String) -> String? {
        let rule = rawRule.trimmingCharacters(in: .whitespaces)
        var tool = rule
        var inner: String?
        if let open = rule.firstIndex(of: "("), rule.hasSuffix(")") {
            tool = String(rule[..<open])
            inner = String(rule[rule.index(after: open)...].dropLast()).trimmingCharacters(in: .whitespaces)
        }
        switch tool {
        case "Bash":
            return inner.map(shell) ?? anyCommand
        case "PowerShell":
            return inner.map { isOnlyWildcard($0) } ?? true ? anyCommand : nil
        case "WebFetch":
            guard inner == nil || inner == "*" || inner?.lowercased() == "domain:*" else { return nil }
            return "That lets the agent download any web page without asking. Web pages can contain hidden instructions that try to trick the AI; limiting it to specific sites, e.g. WebFetch(domain:docs.python.org), is safer."
        case "Edit":
            // `//` is the root of the disk; a single `/` is the project folder.
            switch inner {
            case "//**", "//*", "//":
                return "That lets the agent change any file on your Mac without asking."
            case "~/**", "~/*", "~", "~/":
                return "That lets the agent change any file in your home folder without asking, not only in the project."
            default:
                return nil
            }
        default:
            return nil
        }
    }

    /// The same rule in one spelling, to compare allow, ask and deny lists.
    static func normalized(_ rule: String) -> String {
        rule.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ":*)", with: " *)")
    }

    private static func isOnlyWildcard(_ text: String) -> Bool {
        text.contains("*") && text.allSatisfy { $0 == "*" || $0 == ":" || $0 == " " }
    }

    private static func shell(_ inner: String) -> String? {
        if isOnlyWildcard(inner) { return anyCommand }
        // An exact command without a wildcard is narrow by definition.
        guard inner.contains("*") else { return nil }
        let command = inner.hasSuffix(":*") ? inner.dropLast(2) + " *" : inner[...]
        var words = command.split(separator: " ").map(String.init)

        // Look past `NAME=value` and programs that only start another one.
        while let first = words.first {
            if first.contains("*") { break }
            let isAssignment = first.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil
            guard isAssignment || startsAnotherProgram.contains(basename(first)) else { break }
            words.removeFirst()
            while let next = words.first, next.hasPrefix("-") || next.first?.isNumber == true { words.removeFirst() }
        }
        guard let first = words.first else { return nil }
        // `* --version` also matches `bash -c '…' --version`.
        guard let star = first.firstIndex(of: "*") else {
            return arguments(program: basename(first), Array(words.dropFirst()))
        }
        let prefix = String(first[..<star])
        if prefix.isEmpty { return anyCommand }
        // "rm*" style: the wildcard starts right after the program name.
        return arguments(program: basename(prefix), ["*"])
    }

    private static func arguments(program: String, _ words: [String]) -> String? {
        guard let star = words.firstIndex(where: { $0.contains("*") }) else { return nil }
        let fixed = Array(words[..<star])
        /// Nothing but options stands between the program and the wildcard.
        let onlyFlags = fixed.allSatisfy { $0.hasPrefix("-") }

        switch program {
        case "sudo", "doas":
            return "That lets the agent run commands as an administrator without asking, which can change system settings or anything else on your Mac."
        case "eval":
            return "That lets the agent run any command without asking, hidden inside eval."
        case "osascript":
            return "That lets the agent run any AppleScript without asking, which can control your apps and run any command."
        case "ssh":
            return "That lets the agent run commands on other computers you can sign in to, without asking."
        case "rm":
            return onlyFlags
                ? "That lets the agent delete any file or folder without asking, and files removed this way don't go to the Trash."
                : nil
        case "curl":
            // `curl -X POST *` is as open as `curl *`; a fixed address isn't.
            return fixed.contains { !$0.hasPrefix("-") && ($0.contains(".") || $0.contains(":") || $0.contains("/")) }
                || namesASite(words[star])
                ? nil
                : "That lets the agent download or upload anything on the internet without asking — including sending your files or keys somewhere."
        case "wget":
            return onlyFlags ? "That lets the agent download anything from the internet without asking." : nil
        case "chmod", "chown":
            return onlyFlags
                ? "That lets the agent change file permissions anywhere without asking, which can make private files readable or programs runnable."
                : nil
        case "sh", "bash", "zsh", "fish", "dash", "ksh":
            return onlyFlags ? anyShell : nil
        case "node", "deno", "bun":
            // `bun run …` and `deno task …` run what the project defines.
            if program == "bun", fixed == ["x"] { return runner }
            return onlyFlags && !(program == "bun" && fixed.isEmpty)
                ? "That lets the agent run any JavaScript without asking, which can do anything a command can."
                : nil
        case "perl", "ruby", "php":
            return onlyFlags ? "That lets the agent run any \(program) code without asking, which can do anything a command can." : nil
        case "npx", "bunx", "uvx", "pnpx":
            return onlyFlags ? runner : nil
        case "git":
            if fixed.first == "push" || (fixed.isEmpty && words[star].hasPrefix("push")) {
                return "That lets the agent publish code to your remote repositories without asking."
            }
            return onlyFlags
                ? "That lets the agent run every git command without asking, including ones that publish or throw away work and ones that start other programs."
                : nil
        case "docker", "podman":
            guard onlyFlags || ["run", "exec"].contains(fixed.first) && fixed.dropFirst().allSatisfy({ $0.hasPrefix("-") }) else { return nil }
            return "That lets the agent start any container without asking, which can include access to all your files."
        default:
            if program.range(of: #"^python[0-9.]*$"#, options: .regularExpression) != nil {
                return onlyFlags ? "That lets the agent run any Python code without asking, which can do anything a command can." : nil
            }
            // `uv run *`, `npm exec *`, `direnv exec . *`
            if let subcommands = runnerSubcommands[program], let subcommand = fixed.first,
               subcommands.contains(subcommand),
               fixed.dropFirst().allSatisfy({ $0.hasPrefix("-") || $0 == "." }) {
                return runner
            }
            return startsAnotherProgram.contains(program) && onlyFlags ? anyCommand : nil
        }
    }

    /// Programs whose arguments are another command. Claude Code never
    /// auto-approves `watch`, `setsid`, `flock` or `find -delete` from a
    /// wildcard rule, so those aren't here.
    private static let startsAnotherProgram: Set<String> = [
        "env", "xargs", "timeout", "time", "nice", "nohup", "stdbuf", "command", "builtin", "noglob", "exec",
    ]

    private static let runnerSubcommands: [String: Set<String>] = [
        "uv": ["run", "x"], "npm": ["exec", "x"], "pnpm": ["dlx", "exec"], "yarn": ["dlx", "exec"],
        "devbox": ["run"], "mise": ["exec", "x"], "direnv": ["exec"], "pipx": ["run"], "poetry": ["run"],
    ]

    /// `http://localhost:3000/*` names one site; `https://*` doesn't.
    private static func namesASite(_ word: String) -> Bool {
        var address = word.prefix { $0 != "*" }
        if let scheme = address.range(of: "://") { address = address[scheme.upperBound...] }
        return address.dropFirst().contains("/")
    }

    private static func basename(_ word: String) -> String {
        word.split(separator: "/").last.map(String.init) ?? word
    }
}
