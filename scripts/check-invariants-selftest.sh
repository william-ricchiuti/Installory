#!/bin/bash
# Tests check-invariants.sh itself: every "bad" sample must be refused and
# every "good" one accepted. The samples are only read, never compiled or run.
# Works on macOS (bash 3.2) and Linux.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
REPO="$(dirname "$SCRIPTS")"
TREE="$(mktemp -d "${TMPDIR:-/tmp}/installory-selftest.XXXXXX")"
trap 'rm -rf "$TREE"' EXIT
SAMPLE="App/Sources/Sample.swift"
failures=0
count=0

# A small tree with the real project files and the one real bookmark call.
reset_tree() {
    rm -rf "${TREE:?}/App" "${TREE:?}/Installory"
    mkdir -p "$TREE/App/Sources" "$TREE/Installory/Sources/InstalloryCore"
    cp "$REPO/project.yml" "$TREE/project.yml"
    cp "$REPO/Installory/Package.swift" "$TREE/Installory/Package.swift"
    cp "$REPO/App/Sources/FolderAccessManager.swift" "$TREE/App/Sources/"
    echo "enum Core {}" >"$TREE/Installory/Sources/InstalloryCore/Core.swift"
}

run_check() {
    "$SCRIPTS/check-invariants.sh" --source-root "$TREE" >"$TREE/output" 2>&1
}

report() {
    failures=$((failures + 1))
    echo "✗ $1" >&2
    sed 's/^/    /' "$TREE/output" >&2
}

# Bad samples must be refused because of the sample file, not for some other
# reason such as a broken pattern.
bad() {
    count=$((count + 1))
    printf '%s\n' "$1" >"$TREE/$SAMPLE"
    if run_check || ! grep -q "$SAMPLE" "$TREE/output"; then report "not refused: $1"; fi
}

good() {
    count=$((count + 1))
    printf '%s\n' "$1" >"$TREE/$SAMPLE"
    run_check || report "refused, but harmless: $1"
}

# $1 what changes, $2 the file, $3 an extended sed expression applied to it.
bad_project() {
    count=$((count + 1))
    sed -E "$3" "$TREE/$2" >"$TREE/edited"
    if cmp -s "$TREE/edited" "$TREE/$2"; then
        : >"$TREE/output"
        report "the sample edit changed nothing: $1"
    fi
    mv "$TREE/edited" "$TREE/$2"
    if run_check; then report "not refused: $1"; fi
    reset_tree
}

reset_tree
good 'let nothing = 0'

# --- Running programs
bad 'let p = Process()'
bad 'let p = Foundation.Process()'
bad 'let make = Process.init'
bad 'let url = "https://example.com"; let p = Process()'
bad 'let text = "\(Process().isRunning)"'
bad 'let text = "a \(name("b)")) \(run(Process.self))"'
bad '/* note */ let p = Process()'
bad '/* one
two */ let p = Process()'
bad 'let raw = #"a "quoted" \ // word"#; let p = Process()'
bad 'let text = """
  // not a comment, "quoted"
  """; let p = Process()'
bad 'system("ls")'
bad 'Darwin.system("ls")'
bad 'Darwin.execv(path, arguments)'
bad 'execl("/bin/sh", "sh", nil)'
bad 'posix_spawn(&pid, path, nil, nil, arguments, nil)'
bad 'let s = OSAScript(source: text)'
bad 'let s = NSAppleScript(source: text)'
bad 'let t = try NSUserAppleScriptTask(url: url)'
bad 'let c = NSXPCConnection(serviceName: name)'
bad 'try SMAppService.mainApp.register()'
bad 'let c: AnyClass? = objc_getClass(name) as? AnyClass'
bad 'let c = NSClassFromString(name)'
bad 'let e = NSAppleEventDescriptor.currentProcess()'
bad 'LSOpenCFURLRef(url as CFURL, nil)'
bad 'let c = JSContext()'
bad 'kill(pid, SIGTERM)'
bad 'let mark = /"/; let p = Process()'

# --- Network
bad 'let s = URLSession.shared'
bad 'log("see http://a.b", URLSession.shared.dataTask(with: u))'
bad 'import Network'
bad 'import class Network.NWConnection'
bad '@preconcurrency import Network'
bad 'import CloudKit'
bad 'import MultipeerConnectivity'
bad 'let t = try Data(contentsOf: remoteURL)'
bad 'let t = try Data(
    contentsOf: remoteURL)'
bad 'let t = try String(contentsOf: remoteURL, encoding: .utf8)'
bad 'let i = NSImage(contentsOf: remoteURL)'
bad 'let i = NSImage(byReferencing: remoteURL)'
bad 'let d: Data = try .init(contentsOf: remoteURL)'
bad 'let d = try Data (contentsOf : remoteURL)'
bad 'let t = try NSAttributedString(url: remoteURL, options: [:], documentAttributes: nil)'
bad 'import MapKit'
bad 'let i = InputStream(url: remoteURL)'
bad 'AsyncImage(url: remoteURL)'
bad 'for try await line in remoteURL.lines {}'
bad 'let p = AVPlayer(url: remoteURL)'
bad 'let c = nw_connection_create(endpoint, parameters)'
bad 'let fd = socket(AF_INET, SOCK_STREAM, 0)'
bad 'Darwin.connect(fd, address, length)'
bad 'let store = NSUbiquitousKeyValueStore.default'

# --- Opening things
bad 'NSWorkspace.shared.open(url)'
bad 'NSWorkspace.shared
    .open(url)'
bad 'NSWorkspace.shared // a note
    // another note
    .open(url)'
bad 'let w = NSWorkspace.shared; w.open(url)'
bad 'let w = NSWorkspace . shared; w.open(url)'
bad 'NSWorkspace.shared.recycle([url])'
bad '@Environment(\.openURL) var openURL'

# --- Changing files
bad 'try FileManager.default.removeItem(at: url)'
bad 'try urls.forEach(FileManager.default.removeItem)'
bad 'try FileManager.default.moveItem(at: url, to: other)'
bad 'try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)'
bad 'try data.write(to: url)'
bad 'try data.write (to: url)'
bad 'try data.write(
    to: url)'
bad 'try text.write(toFile: path, atomically: true, encoding: .utf8)'
bad 'let h = try FileHandle(forWritingTo: url)'
bad 'let h = try FileHandle.init(forWritingTo: url)'
bad 'let h = FileHandle(forUpdatingAtPath: path)'
bad 'let o = OutputStream(url: url, append: true)'
bad 'let f = fopen(path, "w")'
bad 'let fd = Darwin.open(path, O_WRONLY | O_CREAT, 0o644)'
bad 'rename(old, new)'
bad 'Darwin.rename(old, new)'
bad 'Darwin.truncate(path, 0)'
bad 'Darwin.remove(path)'
bad 'copyfile(old, new, nil, 0)'
bad 'chmod(path, 0)'
bad 'try url.setResourceValues(values)'
bad 'NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: nil) { _ in }'
bad 'let b = try url.bookmarkData(options: [])'

# --- Unreadable for the checker
bad 'let a = 1 /* never closed'

# --- Harmless code that looks similar
good '// No Process() calls, no URLSession.'
good 'let a = 1 // never Process()'
good '/* Process() /* nested */ URLSession */ let a = 1'
good '/**
 * Process() is never used, and neither is URLSession.
 */
let a = 1'
good 'let text = "Process() and URLSession.shared"'
good 'let text = "a \"quoted\" Process()"'
good 'let text = """
  system("ls"); Process()
  """'
good 'let mark = /\x22/; let more = Lines.init(contentsOf: 3)'
good 'let raw = #"\(Process()) "URLSession" "#'
good 'let script = "rm -rf x; mkdir -p y; chmod +x z"'
good 'let info = ProcessInfo.processInfo'
good 'struct ScriptProcess {}; let kind = Kind.system(1)'
good 'let items = names.remove("a"); let text = Self.truncate(text, to: 3)'
good 'let bytes = try directoryAccess.data(contentsOf: url, maximumBytes: 10)'
good 'list.append(contentsOf: more); let open = isOpen(url)'
good 'NSWorkspace.shared.activateFileViewerSelecting([url])'
good 'let handle = try FileHandle(forReadingFrom: url)'
good 'try await ScriptFileWriter.write(text, to: url)'
good 'Link("Website", destination: website)'

# --- Project files
rm -f "$TREE/$SAMPLE"
bad_project "a remote package" project.yml 's|^    path: ./Installory|&\
  Other:\
    url: https://example.com/other|'
bad_project "a second local package" project.yml 's|^    path: ./Installory|&\
  Other:\
    path: ./Other|'
bad_project "network access through a build setting" project.yml 's|^( *)ENABLE_HARDENED_RUNTIME: YES|&\
\1ENABLE_OUTGOING_NETWORK_CONNECTIONS: YES|'
bad_project "another entitlements file" project.yml 's|^( *)ENABLE_HARDENED_RUNTIME: YES|&\
\1CODE_SIGN_ENTITLEMENTS: Other.entitlements|'
bad_project "no hardened runtime" project.yml 's|ENABLE_HARDENED_RUNTIME: YES|ENABLE_HARDENED_RUNTIME: NO|'
bad_project "a network entitlement" project.yml 's|^( *)com.apple.security.app-sandbox: true|&\
\1com.apple.security.network.client: true|'
bad_project "a network entitlement in quotes" project.yml 's|^( *)com.apple.security.app-sandbox: true|&\
\1"com.apple.security.network.client": true|'
bad_project "an iCloud entitlement" project.yml 's|^( *)com.apple.security.app-sandbox: true|&\
\1com.apple.developer.icloud-services: true|'
bad_project "no hardened runtime for one SDK" project.yml 's|^( *)ENABLE_HARDENED_RUNTIME: YES|&\
\1"ENABLE_HARDENED_RUNTIME[sdk=macosx*]": NO|'
bad_project "code from an unchecked folder" project.yml 's|^      - App/Resources|&\
      - App/Helpers|'
bad_project "a linked framework" project.yml 's|^        product: InstalloryCore|&\
      - sdk: WebKit.framework|'
bad_project "a helper program" project.yml 's|^targets:|&\
  Helper:\
    type: tool|'
bad_project "a build script" project.yml 's|^    dependencies:|    postBuildScripts:\
      - script: ls\
&|'
bad_project "another project file" project.yml 's|^options:|include: [other.yml]\
&|'
bad_project "Core code from another folder" Installory/Package.swift 's|^            name: "InstalloryCore",|&\
            path: "Other",|'
bad_project "no sandbox" project.yml 's|com.apple.security.app-sandbox: true|com.apple.security.app-sandbox: false|'
bad_project "a second dependency of the Core package" Installory/Package.swift 's|^    dependencies: \[|&\
        .package(url: "https://example.com/other", from: "1.0.0"),|'
bad_project "a dependency other than GRDB" Installory/Package.swift 's|groue/GRDB|someone/GRDB|'
bad_project "write access in a bookmark" App/Sources/FolderAccessManager.swift 's|securityScopeAllowOnlyReadAccess|withSecurityScope|g'

# A second bookmark call is fine when it is read-only, and refused when not.
count=$((count + 2))
cat >>"$TREE/App/Sources/FolderAccessManager.swift" <<'SWIFT'
func again(url: URL) -> Data? {
    try? url.bookmarkData(
        options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
    )
}
SWIFT
run_check || report "refused, but harmless: a second read-only bookmark"
cat >>"$TREE/App/Sources/FolderAccessManager.swift" <<'SWIFT'
func writable(url: URL) -> Data? { try? url.bookmarkData(options: [.withSecurityScope]) }
SWIFT
if run_check; then report "not refused: a second bookmark with write access"; fi
reset_tree

ln -s "$REPO/README.md" "$TREE/App/Sources/Linked.swift"
count=$((count + 1))
if run_check; then report "not refused: a linked source file"; fi
rm "$TREE/App/Sources/Linked.swift"

touch "$TREE/App/Sources/helper.m"
count=$((count + 1))
if run_check; then report "not refused: an Objective-C file"; fi

if [ $failures -gt 0 ]; then
    echo "✗ $failures of $count samples gave the wrong answer" >&2
    exit 1
fi
echo "✓ check-invariants.sh gave the right answer for all $count samples"
