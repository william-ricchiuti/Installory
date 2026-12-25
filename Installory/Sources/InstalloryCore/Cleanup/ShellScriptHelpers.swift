import Foundation

/// Quotes one value as a single shell argument.
func shellArgument(_ s: String) -> String {
    guard !s.isEmpty else { return "''" }
    let safeScalars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
    // zsh reads a leading `=` as "the full path of this command".
    if !s.hasPrefix("="), s.unicodeScalars.allSatisfy({ safeScalars.contains($0) }) {
        return s
    }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Returns untrusted metadata safe to interpolate into one physical shell-comment line.
///
/// Printable shell metacharacters are inert after `#`, but a line break would end the
/// comment and could turn the remainder into an active command. Control and newline
/// scalars are replaced with ordinary spaces so comments also cannot carry terminal
/// control sequences or Unicode line separators.
func shellCommentText(_ s: String) -> String {
    let unsafeScalars = CharacterSet.controlCharacters.union(.newlines)
    var sanitized = String.UnicodeScalarView()
    for scalar in s.unicodeScalars {
        if unsafeScalars.contains(scalar) {
            sanitized.append(" ")
        } else {
            sanitized.append(scalar)
        }
    }
    return String(sanitized)
}

/// Escapes characters that are special inside bash double-quoted strings.
func shellDoubleQuoteEscape(_ s: String) -> String {
    s
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "`", with: "\\`")
        .replacingOccurrences(of: "$", with: "\\$")
}

/// Wraps `cmd` in a bash `echo` line, escaping characters special inside double quotes.
func shellEchoLine(for cmd: String) -> String {
    // The command itself is shell-quoted by its renderer, but the preview is
    // terminal output. Strip control characters here so hostile local metadata
    // cannot emit terminal escape sequences when the generated script runs.
    let escaped = shellDoubleQuoteEscape(shellCommentText(cmd))
    return "echo \"→ \(escaped)\""
}

/// Explains, in every generated script header, how the script behaves and how to run it.
/// No apostrophes or exclamation marks: a stock macOS zsh trips over both when a
/// comment is pasted.
let shellScriptExplanationLines = [
    "#",
    "# If a step fails, the script carries on with the others and lists what",
    "# failed at the end. To run it, save it to a file and type:",
    "# bash <file>.sh",
]

/// Lines for one step: show the command, run it, and note it if it failed.
///
/// The check looks at the exit status of exactly this command. Wrapping several
/// commands in `( set -e … ) || …` does not work: the shell ignores `set -e`
/// inside anything on the left of `||`, so only the last command would count.
func shellStepLines(command: String, label: String) -> [String] {
    [
        shellEchoLine(for: command),
        command,
        "[ $? -eq 0 ] || failed+=(\(shellArgument(shellCommentText(label))))",
    ]
}

/// A visible line for something the script leaves for the user to do.
func shellNoticeLine(_ text: String) -> String {
    "echo \"\(shellDoubleQuoteEscape(shellCommentText(text)))\""
}

/// `# === Homebrew Formulae ===` → `Homebrew Formulae`.
func shellGroupLabel(fromHeader header: String) -> String {
    var label = header
    if label.hasPrefix("# === ") { label.removeFirst("# === ".count) }
    if label.hasSuffix(" ===") { label.removeLast(" ===".count) }
    return label
}

/// Assembles a generated script: header comments at the top level (readable,
/// inert), then one `( … )` that holds every executable line, so nothing leaks
/// into the shell that runs it. Steps built with ``shellStepLines(command:label:)``
/// record their own failures; the script ends by listing them and exiting
/// non-zero if there were any. Ctrl-C stops the whole script, not just one step.
///
/// Works in the bash 3.2 that ships with macOS and in zsh. `set -u` is left off
/// on purpose: bash 3.2 treats an empty array as unset.
func assembleStepScript(header: [String], body: [String]) -> String {
    var out = header
    out.append(contentsOf: shellScriptExplanationLines)
    out.append("(")
    out.append("failed=()")
    out.append("trap 'exit 130' INT")
    out.append(contentsOf: body)
    out.append("")
    out.append("if [ ${#failed[@]} -gt 0 ]; then")
    out.append("  echo \"These steps failed:\" >&2")
    out.append("  printf '  %s\\n' \"${failed[@]}\" >&2")
    out.append("  exit 1")
    out.append("fi")
    out.append("echo \"Done.\"")
    out.append(")")
    return out.joined(separator: "\n") + "\n"
}

/// Wraps a script so it can be pasted straight into Terminal.
///
/// Pasted as it is, a script fails in a stock macOS zsh: `#` is not a comment
/// there, and `!` in the first line is read as history. Here the script is handed
/// to `bash` as a quoted block on a spare file descriptor, so the user's own shell
/// never reads it and questions such as a password prompt still work. The wrapped
/// text also runs when saved to a file.
public func shellPasteableText(for script: String) -> String {
    let lines = Set(script.components(separatedBy: .newlines))
    // The closing word must not appear as a line of the script (a folder name can
    // hold line breaks), or the rest would run in the user's own shell.
    var marker = "INSTALLORY_END"
    var counter = 2
    while lines.contains(marker) {
        marker = "INSTALLORY_END_\(counter)"
        counter += 1
    }
    return "bash /dev/fd/3 3<<'\(marker)'\n" + script + marker + "\n"
}
