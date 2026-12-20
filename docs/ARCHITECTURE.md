# Installory architecture

For engineers and reviewers. Describes the code on `main` in November 2026
(1.6.1, the current App Store version). User-facing features are in [README.md](../README.md).

## Design rules

Everything below follows four rules. CI checks the first two in the source and
in the built app (a tripwire, not a proof; see "Invariants and CI").

1. **No subprocesses.** Production Swift never calls `Process()`. Scanners
   learn everything from files on disk; a package manager that can only be
   queried by running it is a deliberate gap.
2. **No networking.** No `URLSession`, `URLRequest`, `Network.framework` or
   similar. Package descriptions are bundled (`descriptions.json`). Links in
   Settings open the user's browser; the system rating prompt
   (`requestReview`), which macOS runs, is the only thing the app itself may
   send. So user-facing copy says Installory "never sends your data anywhere
   and has no internet code of its own", not "never connects to the
   internet".
3. **Read-only.** The app never installs, removes or edits anything. Cleanup is
   a generated script the user reads and runs. Writes happen only to the app's
   own database and to a destination the user picks in a Save panel.
4. **Bounded and private.** Reads through `DirectoryAccessProvider`'s bounded
   readers have a byte limit; some scanner metadata reads and Saved Setup
   import don't yet (bounded reads are planned for 1.6.2). Data from shell
   history, agent logs and AI tool configs is redacted or masked before it is
   stored or shown, and personal folders (Documents, Desktop, Pictures,
   Library and others, `PersonalFolders`) are skipped when looking for
   projects and Python environments.

## Package layout

```
Installory/                     Swift package "InstalloryCore" (no UI, no AppKit)
  Sources/InstalloryCore/
    Foundation/                 DirectoryAccessProvider, UserHome, PathDiscovery,
                                bounded readers/sizers, Python discovery
    Scanners/                   one PackageScanner per manager, ScanCoordinator,
                                ScanInventoryReconciler, ProjectWorkspaceScanner
    Models/                     Package, RemovalSafety, duplicates, FreeUpSpace,
                                AIAttribution, analyses
    Persistence/                GRDB Database, Migrations (v1–v6), DAOs
    Provenance/                 shell/agent-log collectors, InstallCommandDetector,
                                ProvenanceCollector, ProvenanceRedactor,
                                NarrativeRenderer  (user-facing name: Install History)
    AgentConfig/                AI Setup audit: MCP servers, instruction files,
                                permissions, findings, secret masking, mini TOML parser
    Guidance/                   Checkup (Home rows), AgentPromptBuilder,
                                HomePathRedactor
    Cleanup/                    ScriptGenerator, ReinstallScriptGenerator,
                                ShellScriptHelpers, Denylist, ManagerBinaryResolver
    Snapshots/                  SnapshotManager, SnapshotDiff, Baseline (Saved Setup)
    Export/                     CSV/Markdown/JSON export, environment report
    Descriptions/ Demo/         bundled description lookup, sample data
  Tests/InstalloryCoreTests/    XCTest + Swift Testing, fixtures

App/
  Sources/                      SwiftUI app; AppCoordinator (@Observable,
                                main actor) owns state and calls Core;
                                FolderAccessManager owns bookmarks
  Tests/                        app-target tests (coordinator, onboarding,
                                Home checkup, canonical directories)
  Resources/                    assets, PrivacyInfo.xcprivacy, notices,
                                descriptions.json
project.yml                     XcodeGen source of truth (Installory.xcodeproj
                                is generated and gitignored)
scripts/check-invariants.sh     product invariant gate
```

The only dependency is GRDB (7.10.x).

## Scan pipeline

```mermaid
flowchart LR
    B[FolderAccessManager<br/>read-only security-scoped bookmarks] --> P[DirectoryAccessProvider<br/>bounded reads, metadata, listing]
    P --> S1[BrewScanner]
    P --> S2[Pip / Pipx / UvTool]
    P --> S3[Npm / Cargo / Gem / Mas]
    P --> S4[AgentSkill / AgentCli /<br/>EditorExtension]
    S1 & S2 & S3 & S4 --> C[ScanCoordinator<br/>AsyncStream of ScanEvent]
    C --> R[ScanInventoryReconciler<br/>per-partition merge]
    R --> AC[AppCoordinator<br/>swap once, persist]
    AC --> D[(GRDB: PackageDAO,<br/>ScanRunDAO, PackageUserStateDAO)]
    AC --> UI[SwiftUI views]
    AC --> W[ProjectWorkspaceScanner]
    AC -->|opt-in, home grant| PV[ProvenanceCollector]
    PV --> PR[ProvenanceRedactor] --> PD[(ProvenanceDAO)]
    AC --> AG[AgentConfigAuditor] --> G[Guidance:<br/>Checkup, AgentPromptBuilder]
    G --> UI
```

1. **Access.** `FolderAccessManager` (App) resolves the user's read-only
   security-scoped bookmarks and starts access. Core code never touches
   bookmarks; it reads through `DirectoryAccessProvider`
   (`SystemDirectoryAccessProvider` in production, in-memory fakes in tests).
   Its bounded readers take a byte limit and fail with `readLimitExceeded`
   rather than loading an unbounded file (not every scanner uses them yet;
   see rule 4).
2. **Scanners.** Each `PackageScanner` reads one manager's on-disk metadata
   (Homebrew Cellar/Caskroom receipts, `dist-info`, `package.json`, Cargo's
   `.crates2.json`, gem specs, App Store receipts, `SKILL.md`, editor extension
   manifests) and returns `[Package]`. A scanner can manage more than one
   partition (`managedPackageManagers`).
3. **ScanCoordinator** runs scanners concurrently with timeouts and emits
   `scannerStarted`, `scannerFinished(manager, status, packages)` and
   `allFinished` events.
4. **ScanInventoryReconciler** merges each finished scanner into a
   double-buffer copy of the last-known inventory. A successful scanner
   replaces only the partitions it observed; a failed, skipped or timed-out
   scanner keeps its old partition, so a hiccup never looks like a mass
   uninstall and never cascades deletes into install history.
5. **AppCoordinator** swaps the new inventory in once, persists it with
   `PackageDAO.replaceAll` and a `ScanRun` record, takes the automatic
   first-scan snapshot, then runs project-workspace discovery (in memory only)
   and, last, install history.
6. **Analyses** (removal safety, duplicates, Possibly Unused, Free-up-space
   bundle, Size on disk, agent-stack health) are pure functions over the
   inventory and are recomputed from it, not stored.

### Install history (provenance) pipeline

Off by default. Runs only when the user turns it on and a bookmark covers the
real home folder, and only after packages are saved (evidence rows reference
`packages.id`).

```
ShellHistoryCollector  ClaudeCodeLogCollector  CodexLogCollector  OpenCodeLogCollector
            \                    |                     |                 /
             +-----> InstallCommandDetector (install commands only) <---+
                                   |
                     ProvenanceCollector (bucket by manager + name,
                                   match by scope and time)
                                   |
                     ProvenanceRedactor (SecretRedaction core, home path, length caps)
                                   |
                     ProvenanceDAO  -->  NarrativeRenderer / AIAttribution
```

`wasInstalledByAIAssistant` and `AgentAttribution` label a package as installed
by Claude Code, Codex or opencode. Absence of evidence means "unknown", never
"installed by you".

## AI Setup audit (`AgentConfig/`)

`AgentConfigAuditor.audit()` is pure, synchronous and read-only. It takes the
real home directory and the granted project roots as inputs and reads through
`DirectoryAccessProvider` with per-file limits (2 MB for config and instruction
files, 16 MB for `~/.claude.json`, plus caps on projects, servers, rules and
hooks).

| Collector | Reads |
|---|---|
| `MCPServerCollector` | `~/.claude.json` (only `mcpServers` and per-project MCP keys), Claude Desktop `claude_desktop_config.json`, `~/.cursor/mcp.json`, VS Code `mcp.json`, `~/.codex/config.toml` `[mcp_servers]`, opencode `opencode.json(c)`; per project `.mcp.json`, `.cursor/mcp.json`, `.vscode/mcp.json`, `opencode.json(c)` |
| `InstructionFileCollector` | global `~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md`, `~/.config/opencode/AGENTS.md`, `~/.gemini/GEMINI.md`; per project `CLAUDE.md`, `CLAUDE.local.md`, `.claude/CLAUDE.md`, `AGENTS.md`, `GEMINI.md`, `.cursorrules`, `.cursor/rules/*.md(c)`, `.github/copilot-instructions.md`, `.windsurfrules` |
| `PermissionProfileCollector` | `~/.claude/settings.json`, project `.claude/settings.json` and `.claude/settings.local.json`, Codex `config.toml` |

`AgentConfigFindingRules` turns the collected data into `AgentConfigFinding`s
with a severity (info / warning / critical), a category (MCP servers,
instructions, permissions, config files), a plain-English explanation and fix.
Examples: a server defined differently in two places, a missing server program
(looked up in Homebrew, `/usr/local/bin`, `~/.local/bin`, `~/.cargo/bin`,
`~/.bun/bin`, `~/.volta/bin` and `~/.nvm` node versions, without running
anything), remote servers, literal secrets, broken instruction-file symlinks,
oversized instruction files, `AGENTS.md` not read by Claude Code, "run any
command without asking" modes, broad allow rules, auto-running hooks.

**Secret handling.** `SecretRedaction` (Foundation) is the one shared core
for both AI tool settings and Install History: private keys, webhook URLs,
credentials in URLs, `Bearer`/`Basic`/`token` values, password flags
(`curl -u`, `docker login -p`, `mysql -p`, `sshpass -p`), key/value pairs whose
key name has a credential segment, and well-known token formats. Its
lookaheads are bounded so a very long line stays fast. Install History never stores a session's first user message, and
migration v6 re-redacts history saved by older versions.
`AgentConfigSecretMasker` masks at parse time with it, and also masks the
literal default in `${NAME:-default}` references: values
under keys containing KEY / TOKEN / SECRET / PASSWORD / AUTH, values matching
well-known token formats (`sk-…`, `ghp_…`, `xox…-`, `AKIA…`, JWTs and others),
secret-looking CLI flags and URL query parameters. A masked value keeps at most
the first four characters. Environment references such as `${GITHUB_TOKEN}` or
`{env:TOKEN}` are kept verbatim because they are not secrets. Permission rules
and hook commands go through `redactCommand`. Raw values never leave the
collector. `~/.claude.json` is decoded, the MCP keys are plucked, and the rest
(account, history, caches) is discarded immediately.

`AppCoordinator.runAgentConfigAudit` runs the auditor off the main actor
during each full scan, but only while a grant covers the real home folder; it
holds security-scoped access for the duration. Results stay in memory (they
are not written to the database). `AISetupView` (⌘3) presents them, and
`checkupInput()` feeds finding counts (critical→high, warning→medium,
info→low) and the number of literal keys into the Home checkup's AI-tools and
secrets rows. Without a home grant those rows show "not checked".

## Guidance (`Guidance/`)

- **`Checkup`** turns plain counts (`CheckupInput`) into four `CheckupRow`s for
  Home: installed tools, AI tools, secrets, space. Each row is `good`,
  `attention` or `unknown`, and coverage gaps (no home grant, check disabled)
  produce `unknown` with a sentence saying what to grant, rather than a false
  "all good".
- **`AgentPromptBuilder`** builds copyable prompts: removal, duplicate,
  cleanup, finding, and the setup summary ("Copy My Setup", capped at 4,000
  characters by default). It is pure (no filesystem, process or network). Every
  prompt ends with fixed guardrails (explain each command and wait for OK; no
  `sudo`, `--break-system-packages` or `rm -rf` without asking; make changes
  reversible). The `.exposedSecret` finding kind has no field for a value, only
  a sanitized key name and file paths, so a secret cannot reach the clipboard
  through it.
- **`HomePathRedactor`** renders paths under home as `~/…` in prompts and
  reports.

The App's `AskAgentButton` copies the prompt to the pasteboard. Nothing is sent.

## Cleanup script generation (`Cleanup/`)

`ScriptGenerator` produces a Bash script for single or bulk removal; the user
reviews it in a sheet, then copies or saves it. Installory never runs it.

- `ManagerBinaryResolver` targets the exact manager client per installation
  (for example the specific Python interpreter or npm prefix), grouped by
  `Package.qualifier`.
- `Denylist` keeps system-critical packages out as comments.
- Strategies: uninstall via the manager, or Move to Trash for file-backed
  items; `isRemovalScriptEligible(strategy:)` decides per package, and
  comment-only rows are not eligible.
- Every executable line runs inside one outer `( … )` subshell, so pasting
  cannot change or close the user's shell. Inside it, each manager group
  (and each Python, Node or Ruby installation) runs in its own strict-mode
  subshell: a group stops at its first error, the other groups still run,
  and the script ends by naming the groups that failed. The script sheet
  adds a "How to run this" section that recommends saving the file and
  running it with `bash`.
- Move to Trash names each item after its own folder (never package
  metadata), unique within the script, under a quoted
  `"$HOME/.Trash/installory-<time>"`. Package names starting with `-`, and
  pip packages on Homebrew's Python (PEP 668), get an explanatory comment
  instead of a command and are not eligible for cleanup.
- Bulk cleanup takes a snapshot first; `ReinstallScriptGenerator` produces the
  matching restore script.

## Sandbox and bookmarks

- Entitlements are exactly: `app-sandbox`, `files.bookmarks.app-scope`, and
  `files.user-selected.read-write` (Save panel destinations only).
- Scanning bookmarks are created with `.securityScopeAllowOnlyReadAccess`.
- **Real-home pitfall.** In the sandbox,
  `FileManager.default.homeDirectoryForCurrentUser` and `NSHomeDirectory()`
  return `~/Library/Containers/<bundle-id>/Data`. Code that builds
  `~/.claude`, `~/.cargo` or `~/.nvm` from them finds nothing, silently. Always
  use `UserHome.directory`, which reads the account's home from `getpwuid`.
  Knowing the path grants no access; reads still need a bookmark that covers
  it. Core types take the home directory as an injected parameter so tests can
  point them at fixtures.
- Onboarding asks for the home folder (and, separately, Homebrew's prefix when
  it is outside home) and shows a "Reads / Doesn't open" list (a code-level promise; the home grant itself is broad).

## Invariants and CI

`scripts/check-invariants.sh` fails the build when, in Swift code under
`Installory/Sources` or `App/Sources` (comments ignored, including a trailing
`// …` or a one-line `/* … */`):

- a subprocess or dynamic-loading API appears: `Process` in any form
  (`Process()`, `Foundation.Process`, a stored metatype), `posix_spawn`,
  `fork`/`exec*`/`system(`, `popen`, `NSTask`, `NSUserScriptTask`,
  `NSUserUnixTask`, `NSAppleScript`, `dlopen`/`dlsym`, `NSClassFromString`;
- a networking API appears: `URLSession`, `URLRequest`, `URLProtocol`, the
  `NW*` types, `CFNetwork`/`CFStream*`, `NSURLConnection`, `WKWebView`,
  `SFSafariViewController`, `getaddrinfo`, `socket(`, or `import` of Network,
  WebKit or SafariServices;
- the app opens URLs or apps (`NSWorkspace.shared.open…`, `openURL`);
- a file is deleted, moved, copied, linked or has its attributes changed, or a
  write happens outside the two files that save user-chosen exports
  (`AppCoordinator`, `ScriptSheetView`);
- `bookmarkData(` is called anywhere but `FolderAccessManager`, or that file
  loses `.securityScopeAllowOnlyReadAccess`;
- the entitlements file or `project.yml` differs from the three approved keys;
- `Installory.xcodeproj` is tracked in Git.

`scripts/check-invariants.sh --binary <Installory.app>` checks the compiled app
as well: no imported subprocess, socket, `getaddrinfo`, `nw_*` or `dlopen`
symbols and no `NSTask`/`NSURLSession`/`WKWebView`-style classes (`nm -u`); no
Network, WebKit, CFNetwork, NetworkExtension or SafariServices framework
(`otool -L`); only allowed web addresses in its strings; and, when signed, the
three entitlements and no network entitlement.

The source check is pattern-based; it is a tripwire, not a proof. The binary
check catches what a renamed or indirect call would slip past it. Code review
still matters.

`.github/workflows/test.yml` runs on pushes to `main` and on pull requests
(macOS 15 runners):

- **InstalloryCore job:** invariants, `swift build`, XCTest
  (`--disable-swift-testing`), then Swift Testing (`--disable-xctest`), both
  with `--no-parallel`; then sample cleanup scripts (every manager, plus names
  with spaces, quotes and `$(…)`) are written, never run, and linted with
  `shellcheck -S warning`.
- **InstalloryApp job:** pinned, checksum-verified XcodeGen; regenerate the
  project; invariants again; Debug app tests unsigned; unsigned Release build;
  the binary check on that build. The test step also fails when the test host
  crashed, because xcodebuild relaunches a crashed host and can still report
  success (Xcode 27 doesn't log the relaunch, so the step looks for new
  Installory crash reports too).

## Testing strategy

- **Core** (as of 2026-11-23: 1,006 Swift Testing and 36 XCTest tests): scanners and auditors run against
  fixture trees through in-memory `DirectoryAccessProvider` fakes, never the
  developer's real home. AgentConfig has fixture configs for every supported
  client (`Fixtures/agent-config/`), including secrets that must come out
  masked. Other suites cover reconciliation, migrations, provenance matching
  and redaction, script output (subshell wrapping, eligibility), prompt
  guardrails and redaction, checkup rows, and `UserHome`.
- **App** (as of 2026-11-23: 92 Swift Testing and 3 XCTest tests): coordinator persistence, onboarding
  flow and access plan, Home checkup mapping, canonical directories.
- **Manual:** a signed, sandboxed build with a real home-folder grant is the
  only way to exercise bookmarks end to end; see the hands-on step in
  [RELEASE.md](../RELEASE.md).
