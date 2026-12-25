#!/bin/bash
# Checks Installory's product invariants: no subprocesses, no networking,
# read-only access, exactly the approved entitlements, read-only bookmarks.
#
# Usage:
#   scripts/check-invariants.sh                      # source and project checks
#   scripts/check-invariants.sh --binary <App.app>   # also inspect a built app
#   scripts/check-invariants.sh --source-root <dir>  # source, project.yml and
#                                                    # Package.swift rules only,
#                                                    # on another tree (used by
#                                                    # check-invariants-selftest.sh)
#
# The source checks are pattern-based tripwires; the binary check looks at what
# the compiled app actually imports, links and embeds, which source tricks
# (typealiases, string-built class names, split lines) can't hide.
#
# Must run with macOS's own bash 3.2, awk, sed and grep.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

SOURCE_DIRS=(Installory/Sources App/Sources)
ENTITLEMENTS="App/Installory.entitlements"

# Files that may write: the app's own data folder and Save-panel destinations.
WRITE_ALLOWED_FILES=(App/Sources/AppCoordinator.swift App/Sources/Views/ScriptSheetView.swift)

# Files that may use `Data(contentsOf:)`, which also accepts a web address:
# the one file reader, the bundled descriptions, and files the user picks in an
# Open panel.
READ_ALLOWED_FILES=(
    Installory/Sources/InstalloryCore/Foundation/DirectoryAccessProvider.swift
    Installory/Sources/InstalloryCore/Descriptions/DescriptionStore.swift
    Installory/Sources/InstalloryCore/Snapshots/SetupFile.swift
    App/Sources/AppCoordinator.swift
)

# Hosts allowed in URLs embedded in the built app (Settings links, the
# repository link, and the Cargo registry index name the Cargo scanner reads).
ALLOWED_URL_HOSTS=(installory.app github.com index.crates.io apple.com www.apple.com)

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/installory-invariants.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
CODE_INDEX="$WORK_DIR/code.txt"

fail() {
    echo "✗ $*" >&2
    exit 1
}

require_file() {
    [ -f "$1" ] || fail "Required file is missing: $1"
}

# Writes the production code to $CODE_INDEX once, as "file<TAB>line<TAB>code",
# with comments removed and the text inside string literals blanked. Code inside
# a string's \( … ) is kept, because it runs. So "https://…" on a line doesn't
# hide what follows it, and documentation such as "No Process() calls" doesn't
# trip a rule. Not a full Swift lexer (regex literals aren't recognised); a file
# that ends inside a comment or string is reported instead of trusted.
build_code_index() {
    local unreadable
    # shellcheck disable=SC2016 # the awk program is meant to stay unexpanded
    find "${SOURCE_DIRS[@]}" -type f -name '*.swift' -print0 \
        | LC_ALL=C xargs -0 awk '
            # The stack holds what the scanner is inside of:
            #   I  an interpolation (paren[top] counts its open parentheses)
            #   S  a string (hashes[top] = number of #, multi[top] = """)
            #   C  a block comment (they nest)
            # An empty stack is ordinary code.
            function push(k) { top++; kind[top] = k; paren[top] = 0; hashes[top] = 0; multi[top] = 0 }
            function finish() {
                if (previous != "" && top > 0) print "UNREADABLE\t" previous
                top = 0
            }
            FNR == 1 { finish(); previous = FILENAME }
            {
                rest = $0
                code = ""
                gsub(/\t/, " ", rest)
                while (rest != "") {
                    state = (top > 0) ? kind[top] : ""
                    if (state == "C") {
                        if (!match(rest, /\/\*|\*\//)) break
                        token = substr(rest, RSTART, 2)
                        rest = substr(rest, RSTART + 2)
                        if (token == "/*") push("C"); else top--
                    } else if (state == "S") {
                        if (!match(rest, /["\\]/)) break
                        token = substr(rest, RSTART, 1)
                        rest = substr(rest, RSTART + 1)
                        marks = substr("################", 1, hashes[top])
                        if (token == "\\") {
                            if (substr(rest, 1, hashes[top]) != marks) continue
                            rest = substr(rest, hashes[top] + 1)
                            if (substr(rest, 1, 1) == "(") { push("I"); code = code " (" }
                            rest = substr(rest, 2)
                        } else if (multi[top]) {
                            if (substr(rest, 1, 2 + hashes[top]) != ("\"\"" marks)) continue
                            rest = substr(rest, 3 + hashes[top])
                            code = code "\""
                            top--
                        } else {
                            if (substr(rest, 1, hashes[top]) != marks) continue
                            rest = substr(rest, 1 + hashes[top])
                            code = code "\""
                            top--
                        }
                    } else {
                        if (!match(rest, /#*"|\/\/|\/\*|[()]/)) { code = code rest; break }
                        token = substr(rest, RSTART, RLENGTH)
                        code = code substr(rest, 1, RSTART - 1)
                        rest = substr(rest, RSTART + RLENGTH)
                        if (token == "//") break
                        if (token == "/*") { push("C"); code = code " "; continue }
                        if (token == "(") { if (state == "I") paren[top]++; code = code "("; continue }
                        if (token == ")") {
                            code = code ")"
                            if (state == "I") { if (paren[top] == 0) top--; else paren[top]-- }
                            continue
                        }
                        push("S")
                        hashes[top] = length(token) - 1
                        code = code "\""
                        if (substr(rest, 1, 2) == "\"\"") { multi[top] = 1; rest = substr(rest, 3) }
                    }
                }
                # A one-line string cannot continue on the next line. If one
                # seems to, its quote was something else, such as part of a
                # regex literal, and the rest of the line was not checked.
                if (top > 0 && kind[top] == "S" && !multi[top]) print "UNREADABLE\t" FILENAME ":" FNR
                while (top > 0 && kind[top] == "S" && !multi[top]) top--
                gsub(/ +\. +/, ".", code)
                sub(/^ +/, "", code)
                sub(/ +$/, "", code)
                if (code != "") print FILENAME "\t" FNR "\t" code
            }
            END { finish() }' >"$CODE_INDEX"
    unreadable="$(grep '^UNREADABLE' "$CODE_INDEX" || true)"
    [ -z "$unreadable" ] || fail "A comment or a string doesn't end here, so the code can't be checked (write a quote in a regex literal as \\x22):
$unreadable"
    [ -s "$CODE_INDEX" ] || fail "No production Swift source found"
}

# Prints "file:line:code" for every match of an extended regex in production
# code. A call split over lines is joined before matching: a line that starts
# with "." or "(", or follows one ending in "(", "." or `import`, belongs to the
# line before it.
code_matches() {
    # The pattern travels through the environment: awk's -v would process its
    # backslash escapes and turn `\(` into a bare `(`.
    # shellcheck disable=SC2016 # the awk program is meant to stay unexpanded
    INVARIANT_PATTERN="$1" LC_ALL=C awk -F '\t' '
        function flush(    text, base, at, i) {
            text = joined
            base = 0
            while (text != "" && match(text, pat)) {
                # Report the line on which the match ends.
                at = base + RSTART + RLENGTH - 1
                for (i = parts; i > 1 && offset[i] >= at; i--) ;
                print file ":" line[i] ":" piece[i]
                base += RSTART + RLENGTH - 1
                text = substr(text, RSTART + RLENGTH)
            }
            joined = ""
            parts = 0
        }
        BEGIN { pat = ENVIRON["INVARIANT_PATTERN"] }
        {
            if ($1 != file || !(joined ~ /[(.]$/ || joined ~ /(^|[^A-Za-z0-9_])import$/ || $3 ~ /^[.(]/)) flush()
            file = $1
            parts++
            offset[parts] = length(joined)
            line[parts] = $2
            piece[parts] = $3
            joined = joined (joined ~ /import$/ ? " " : "") $3
        }
        END { flush() }' "$CODE_INDEX"
}

# Fails when `pattern` appears in production code outside `allowed` files.
#   $1 label, $2 pattern, $3… allowed files (optional)
reject_swift_pattern() {
    local label="$1"
    local pattern="$2"
    shift 2
    local matches allowed
    matches="$(code_matches "$pattern")"
    for allowed in "$@"; do
        matches="$(printf '%s\n' "$matches" | grep -Fv "${allowed}:" || true)"
    done
    matches="$(printf '%s\n' "$matches" | sed '/^$/d')"
    if [ -n "$matches" ]; then
        echo "✗ $label found in production Swift source:" >&2
        printf '%s\n' "$matches" >&2
        exit 1
    fi
}

matches_pattern() {
    local pattern="$1"
    local file="$2"
    grep -Eq "$pattern" "$file"
}

count_pattern() {
    local pattern="$1"
    local file="$2"
    grep -Ec "$pattern" "$file" || true
}

check_binary() {
    local app="$1"
    local executable
    [ -d "$app" ] || fail "App bundle not found: $app"
    executable="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
    [ -f "$executable" ] || fail "App executable not found: $executable"

    # Each tool must succeed and print something any Swift app has. Otherwise a
    # tool that failed would look the same as "nothing forbidden found".
    local imports="$WORK_DIR/imports.txt" libraries="$WORK_DIR/libraries.txt" texts="$WORK_DIR/strings.txt"
    nm -u "$executable" | awk '{ print $NF }' >"$imports" || fail "nm could not read the built app"
    grep -Eq '^_(swift_|objc_)' "$imports" || fail "nm listed no Swift or Objective-C imports; the check can't be trusted"
    otool -L "$executable" >"$libraries" || fail "otool could not read the built app"
    grep -q '/Foundation\.framework/' "$libraries" || fail "otool did not list Foundation; the check can't be trusted"
    strings -a "$executable" >"$texts" || fail "strings could not read the built app"
    [ -s "$texts" ] || fail "strings printed nothing; the check can't be trusted"

    # 1. No subprocess, socket or URL-loading imports, and no C calls that
    #    change files. (FileManager calls go through Objective-C messages and
    #    don't show here; the source rules cover those.)
    local forbidden
    # shellcheck disable=SC2016 # literal $ in the regex
    forbidden="$(grep -E '^_(posix_spawn|posix_spawnp|fork|vfork|execv|execve|execvp|execvP|execl|execle|execlp|system|popen|socket|connect|getaddrinfo|nw_[a-z_]+|CFStreamCreatePairWithSocket.*|CFSocketCreate.*|CFReadStreamCreateForHTTPRequest|dlopen|rename|renamex_np|truncate|ftruncate|copyfile|clonefile|chmod|fchmod|unlink|rmdir|fopen)$|_OBJC_CLASS_\$_(NSTask|NSURLSession|NSURLConnection|NSURLSessionTask|WKWebView|NSAppleScript|NSUserScriptTask|NSUserUnixTask|NSUserAppleScriptTask|NSUserAutomatorTask|OSAScript|NSXPCConnection|SMAppService|NSUbiquitousKeyValueStore|CKContainer|MCSession|AVPlayer)$' "$imports" || true)"
    [ -z "$forbidden" ] || fail "Forbidden imports in the built app:
$forbidden"

    # 2. No networking or web frameworks linked.
    local linked
    linked="$(grep -E '/(Network|WebKit|CFNetwork|NetworkExtension|SafariServices|CloudKit|MultipeerConnectivity|OSAKit|ServiceManagement|AVFoundation|AVKit)\.framework/' "$libraries" || true)"
    [ -z "$linked" ] || fail "Forbidden frameworks linked into the built app:
$linked"

    # 3. Every embedded web address points at an allowed host.
    local host allowed ok bad=""
    while IFS= read -r host; do
        [ -n "$host" ] || continue
        ok=0
        for allowed in "${ALLOWED_URL_HOSTS[@]}"; do
            [ "$host" = "$allowed" ] && ok=1
        done
        [ $ok -eq 1 ] || bad="$bad $host"
    done < <(grep -aoE 'https?://[A-Za-z0-9.-]+' "$texts" | sed -E 's#^https?://##' | sort -u)
    [ -z "$bad" ] || fail "Unexpected web addresses in the built app:$bad"

    # 4. Entitlements. An unsigned build is only ad-hoc (linker) signed and
    #    carries none, so there is nothing to check. Anything that does carry
    #    entitlements, or is signed with a real identity, must have
    #    exactly the approved ones. Decisions use exit codes,
    #    not tool output: older plutil prints its errors on stdout.
    local entitlements_file="$WORK_DIR/entitlements.plist" signature extra
    codesign -d --entitlements - --xml "$app" >"$entitlements_file" 2>/dev/null || : >"$entitlements_file"
    if [ -s "$entitlements_file" ] && plutil -lint -s "$entitlements_file" >/dev/null 2>&1; then
        for key in com.apple.security.app-sandbox com.apple.security.files.bookmarks.app-scope com.apple.security.files.user-selected.read-write; do
            [ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$entitlements_file" 2>/dev/null)" = "true" ] \
                || fail "Signed app is missing entitlement $key"
        done
        if grep -q 'com\.apple\.security\.network\.' "$entitlements_file"; then
            fail "Signed app has a network entitlement"
        fi
        # Exactly the approved set. Xcode adds the application, team and beta
        # identifiers when it signs, and get-task-allow for development builds.
        extra="$(grep -oE 'com\.apple\.(security|developer|private)\.[A-Za-z0-9._-]+' "$entitlements_file" \
            | sort -u \
            | grep -vE '^com\.apple\.(security\.(app-sandbox|files\.bookmarks\.app-scope|files\.user-selected\.read-write|get-task-allow)|developer\.team-identifier)$' || true)"
        [ -z "$extra" ] || fail "Signed app has entitlements nobody approved:
$extra"
    elif signature="$(codesign -dv "$app" 2>&1)" && ! grep -q '^Signature=adhoc' <<<"$signature"; then
        # Captured first: grep -q closing a pipe early would fail codesign
        # with SIGPIPE under pipefail.
        fail "Signed app has no entitlements; it must be sandboxed"
    else
        echo "  Unsigned (ad-hoc) build without entitlements: entitlement check skipped"
    fi

    echo "✓ Built app passes the binary checks: $app"
}

BINARY_APP=""
SOURCE_ONLY=0
case "${1:-}" in
    "") ;;
    --binary)
        [ -n "${2:-}" ] || fail "Usage: $0 --binary <App.app>"
        case "$2" in
            /*) BINARY_APP="$2" ;;
            *) BINARY_APP="$PWD/$2" ;;
        esac
        ;;
    --source-root)
        [ -d "${2:-}" ] || fail "Usage: $0 --source-root <dir>"
        REPO_ROOT="$(cd "$2" && pwd)"
        SOURCE_ONLY=1
        ;;
    *) fail "Unknown option: $1" ;;
esac
cd "$REPO_ROOT"

command -v grep >/dev/null 2>&1 || fail "grep is required"
command -v find >/dev/null 2>&1 || fail "find is required"
command -v awk >/dev/null 2>&1 || fail "awk is required"
command -v git >/dev/null 2>&1 || fail "git is required"

for directory in "${SOURCE_DIRS[@]}"; do
    [ -d "$directory" ] || fail "Production source directory is missing: $directory"
done

# The rules below read Swift only, so other languages would go unchecked.
other_code="$(find "${SOURCE_DIRS[@]}" -type f \( -name '*.m' -o -name '*.mm' -o -name '*.c' -o -name '*.cc' -o -name '*.cpp' -o -name '*.h' -o -name '*.s' -o -name '*.S' \))"
[ -z "$other_code" ] || fail "Production code must be Swift:
$other_code"

# find doesn't follow links, but Xcode does, so linked code would go unchecked.
linked_code="$(find "${SOURCE_DIRS[@]}" -type l)"
[ -z "$linked_code" ] || fail "Production source directories must not contain links:
$linked_code"

build_code_index

# Start of a name: not the middle of a longer one, and for plain C functions
# not a method call either, unless the module name is spelled out.
NAME='(^|[^[:alnum:]_])'
C_FUNCTION='(^|[^[:alnum:]_.])((Darwin|Foundation|Glibc)\.)?'
END='([^[:alnum:]_]|$)'

# --- No subprocesses -------------------------------------------------------
# Any use of the Process type (calls, `.init`, typealiases, split lines).
reject_swift_pattern \
    "Process usage" \
    "(^|[^[:alnum:]_.])(Foundation\\.)?Process$END"
reject_swift_pattern \
    "Subprocess, automation or dynamic-loading API" \
    "$NAME(posix_spawnp?|NSTask|NSUserScriptTask|NSUserUnixTask|NSUserAppleScriptTask|NSUserAutomatorTask|NSAppleScript|OSAScript|NSXPCConnection|xpc_connection_create[a-z_]*|SMAppService|SMLoginItemSetEnabled|popen|dlopen|dlsym|NSClassFromString|NSSelectorFromString|objc_getClass|objc_lookUpClass|objc_msgSend|_silgen_name|_extern|NSAppleEventDescriptor|AESend[A-Za-z]*|LSOpen[A-Za-z]*|JSContext|JSEvaluateScript|forceTerminate)$END|$C_FUNCTION(fork|vfork|execv|execve|execvp|execvP|execl|execle|execlp|system|kill|killpg)[[:space:]]*\\("

# --- No networking ---------------------------------------------------------
reject_swift_pattern \
    "Networking API usage" \
    "$NAME(URLSession|URLRequest|URLProtocol|NWConnection|NWListener|NWBrowser|NWPathMonitor|NWParameters|NWEndpoint|NWProtocol[A-Za-z]*|nw_[a-z_]+|CFNetwork|CFStream[A-Za-z]*|CFSocket[A-Za-z]*|NSURLConnection|WKWebView|SFSafariViewController|AsyncImage|AVPlayer|AVURLAsset|NSUbiquitousKeyValueStore|NSSharingService|getaddrinfo|gethostbyname)$END|${NAME}import[[:space:]]+((class|struct|enum|protocol|func|var|let|typealias)[[:space:]]+)?(Network|NetworkExtension|WebKit|SafariServices|CFNetwork|CloudKit|MultipeerConnectivity|OSAKit|ServiceManagement|AVKit|AVFoundation|GameKit|MapKit|JavaScriptCore|Carbon)$END|$C_FUNCTION(socket)[[:space:]]*\\(|${NAME}Darwin\\.connect[[:space:]]*\\("
reject_swift_pattern \
    "Reading a URL that could be a web address (read files through DirectoryAccessProvider)" \
    "$NAME(Data|NSData|String|NSString|NSImage|NSDictionary|NSArray|NSAttributedString|AttributedString|XMLParser|InputStream)(\\.init)?[[:space:]]*\\([[:space:]]*(contentsOf|url|byReferencing)[[:space:]]*:|(^|[^[:alnum:]_)>.])\\.init[[:space:]]*\\([[:space:]]*contentsOf[[:space:]]*:|await[^;{]*\\.(lines|resourceBytes)$END" \
    "${READ_ALLOWED_FILES[@]}"
# Only a method called directly on NSWorkspace.shared can be checked, so
# storing it under another name is refused too.
reject_swift_pattern \
    "Opening URLs from code (use a SwiftUI Link the user clicks), or passing NSWorkspace around" \
    "NSWorkspace\\.shared\\.(open|openApplication|openFile|launchApplication|recycle|duplicate|setIcon|unmountAndEjectDevice)[[:space:]]*\\(|NSWorkspace\\.shared([^[:alnum:]_.]|\$)|NSWorkspace[[:space:]]*\\(|${NAME}openURL$END"

# --- Read-only ---------------------------------------------------------------
reject_swift_pattern \
    "File deletion, moves or attribute changes" \
    "$NAME(removeItem|trashItem|copyItem|replaceItem|replaceItemAt|linkItem|createSymbolicLink|setAttributes|setResourceValues?|createFile)$END|$NAME(unlink|rmdir)[[:space:]]*\\(|\\([[:space:]]*for(Writing|Updating)(To|AtPath)?:|$NAME(NSFileCoordinator|FileWrapper|OutputStream|O_WRONLY|O_RDWR|O_CREAT|O_TRUNC|O_APPEND)$END|$C_FUNCTION(fopen|freopen|rename|renamex_np|ftruncate|copyfile|clonefile|chmod|fchmod|chown|mkdir|mkstemp|mkdtemp|symlink|unlinkat|setxattr|removexattr|utimes)[[:space:]]*\\(|${NAME}Darwin\\.(truncate|remove|link)[[:space:]]*\\("
# The app may move its own damaged database aside, inside its own data folder.
reject_swift_pattern \
    "File moves" \
    "${NAME}moveItem$END" \
    Installory/Sources/InstalloryCore/Persistence/Database.swift
reject_swift_pattern \
    "File writes outside the app's data folder and Save-panel destinations" \
    "${NAME}createDirectory$END|\\.write[[:space:]]*\\([[:space:]]*(to|toFile|contentsOf)[[:space:]]*:" \
    "${WRITE_ALLOWED_FILES[@]}"

# --- Project and entitlements --------------------------------------------------
require_file project.yml
require_file Installory/Package.swift

# The only package in the app target is the local one, and the only package
# that one uses is GRDB.
matches_pattern '^[[:space:]]*(-[[:space:]]*)?(url|github):' project.yml && \
    fail "project.yml must not add remote packages"
[ "$(sed -n '/^packages:/,/^[^[:space:]#]/p' project.yml | grep -Ec '^[[:space:]]+path:')" -eq 1 ] || \
    fail "project.yml must declare exactly one package, the local Installory"

# Everything that ends up in the app must come from the folders checked above.
matches_pattern '(^|[[:space:]{,-])"?(include|sdk|framework|carthage|[A-Za-z]*Scripts|preActions|postActions|buildRules|buildToolPlugins|OTHER_[A-Z_]*FLAGS|SWIFT_OBJC_BRIDGING_HEADER)(\[[^]]*\])?"?:' project.yml && \
    fail "project.yml must not add frameworks, scripts, linker flags or other project files"
[ "$(count_pattern '^[[:space:]]*type:[[:space:]]*application[[:space:]]*$' project.yml)" -eq 1 ] && \
    [ "$(count_pattern '(^|[[:space:]{,])type:' project.yml)" -eq "$(count_pattern '^[[:space:]]*type:[[:space:]]*(application|bundle\.(unit-test|ui-testing))[[:space:]]*$' project.yml)" ] || \
    fail "project.yml may only build the app and its tests"
awk '
    /^[[:space:]]*sources:/ { inside = 1; if ($0 !~ /sources:[[:space:]]*$/) print; next }
    inside && /^[[:space:]]*-/ { if ($0 !~ /^[[:space:]]*-[[:space:]]*App\/(Sources|Resources|Tests)[[:space:]]*$/) print; next }
    inside && !/^[[:space:]]*(#.*)?$/ { inside = 0 }' project.yml >"$WORK_DIR/other-sources.txt"
[ ! -s "$WORK_DIR/other-sources.txt" ] || fail "project.yml may only use App/Sources, App/Resources and App/Tests:
$(cat "$WORK_DIR/other-sources.txt")"
[ "$(sed 's#^[[:space:]]*//.*##' Installory/Package.swift | grep -Eo '\.package\([[:space:]]*(url|path|name|id)?' | wc -l | tr -d ' ')" -eq 1 ] || \
    fail "Installory/Package.swift must have exactly one package dependency"
matches_pattern '\.package\(url: "https://github\.com/groue/GRDB\.swift"' Installory/Package.swift || \
    fail "The one package dependency must be GRDB"
matches_pattern '\.(plugin|binaryTarget|systemLibrary|macro|unsafeFlags)\(' Installory/Package.swift && \
    fail "Installory/Package.swift must not add plugins, binaries, macros or unsafe flags"
sed 's#^[[:space:]]*//.*##' Installory/Package.swift | grep -Eq '(^|[^[:alnum:]_])(path|linkerSettings)[[:space:]]*:' && \
    fail "Installory/Package.swift must keep its code in Sources and link nothing extra"

# Build settings can also grant entitlements or point at another file.
matches_pattern 'ENABLE_(OUTGOING|INCOMING)_NETWORK|ENABLE_RESOURCE_ACCESS|ENABLE_FILE_ACCESS|ENABLE_USER_SELECTED_FILES|CODE_SIGN_ENTITLEMENTS|ENABLE_APP_SANDBOX' project.yml && \
    fail "project.yml must not set entitlements through build settings"
[ "$(count_pattern 'ENABLE_HARDENED_RUNTIME' project.yml)" -eq 1 ] && \
    matches_pattern '^[[:space:]]*ENABLE_HARDENED_RUNTIME:[[:space:]]*YES[[:space:]]*$' project.yml || \
    fail "project.yml must set ENABLE_HARDENED_RUNTIME: YES, once"

expected_entitlements=(
    com.apple.security.app-sandbox
    com.apple.security.files.bookmarks.app-scope
    com.apple.security.files.user-selected.read-write
)

for key in "${expected_entitlements[@]}"; do
    escaped_key="${key//./\\.}"
    matches_pattern "^[[:space:]]*${escaped_key}:[[:space:]]*true[[:space:]]*$" project.yml || \
        fail "project.yml must declare entitlement '$key: true'"
done

project_entitlement_count="$(count_pattern '^[^#]*com\.apple\.(security|developer|private)\.' project.yml)"
[ "${project_entitlement_count:-0}" -eq "${#expected_entitlements[@]}" ] || \
    fail "project.yml entitlement set changed: expected exactly ${#expected_entitlements[@]} approved keys"

# --- Read-only bookmarks ---------------------------------------------------------
# The entitlement authorizes explicit save-panel destinations, but every
# persistent scanning bookmark must remain read-only: only one file creates
# bookmarks, and each call there asks for read-only access itself.
reject_swift_pattern \
    "A bookmark outside FolderAccessManager" \
    'bookmarkData[[:space:]]*\(' \
    App/Sources/FolderAccessManager.swift
bookmark_sites="$(code_matches 'bookmarkData[[:space:]]*\(')"
read_only_sites="$(code_matches 'bookmarkData[[:space:]]*\([[:space:]]*options:[[:space:]]*\[[^]]*\.securityScopeAllowOnlyReadAccess')"
[ -n "$bookmark_sites" ] || fail "No bookmarkData( call found in App/Sources/FolderAccessManager.swift"
[ "$(wc -l <<<"$bookmark_sites")" -eq "$(wc -l <<<"$read_only_sites")" ] && [ -n "$read_only_sites" ] || \
    fail "Every bookmarkData( call must ask for .securityScopeAllowOnlyReadAccess:
$bookmark_sites"

if [ $SOURCE_ONLY -eq 1 ]; then
    echo "✓ Source rules pass for $REPO_ROOT"
    exit 0
fi

# --- Entitlements file and generated project (macOS and Git only) ----------------
require_file "$ENTITLEMENTS"
/usr/bin/plutil -lint "$ENTITLEMENTS" >/dev/null
for key in "${expected_entitlements[@]}"; do
    value="$(/usr/libexec/PlistBuddy -c "Print :$key" "$ENTITLEMENTS" 2>/dev/null || true)"
    [ "$value" = "true" ] || fail "Entitlement '$key' must exist and equal true"
done
entitlement_count="$(/usr/bin/plutil -p "$ENTITLEMENTS" | /usr/bin/grep -c ' => ')"
[ "$entitlement_count" -eq "${#expected_entitlements[@]}" ] || \
    fail "Entitlements changed: expected exactly ${#expected_entitlements[@]} approved keys, found $entitlement_count"


require_file scripts/regenerate-xcode.sh
[ -x scripts/regenerate-xcode.sh ] || fail "scripts/regenerate-xcode.sh must be executable"
git check-ignore -q Installory.xcodeproj/__installory_ignore_probe__ || \
    fail "Installory.xcodeproj must remain gitignored; project.yml is the source of truth"
[ -z "$(git ls-files -- 'Installory.xcodeproj/**')" ] || \
    fail "Installory.xcodeproj contains tracked files; project.yml is the source of truth"

echo "✓ Installory product invariants verified"

if [ -n "$BINARY_APP" ]; then
    check_binary "$BINARY_APP"
fi
