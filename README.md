# Installory

**Know what's on your Mac, and what your AI put there.**

Installory is a free Mac app for people who code with AI tools such as Claude
Code, Codex and Cursor. It shows the developer tools installed on your Mac,
which ones an AI installed (if you turn on Install History), settings in your
AI tools worth fixing, and what you could probably remove.

**[Download it from the Mac App Store](https://apps.apple.com/us/app/installory/id6772879429?mt=12)**
(macOS 14 or later). To look around without giving it access to anything,
choose **Explore with Sample Data** when it opens.

It only reads. It never installs, removes or changes software, never runs a
command, and has no internet code of its own. If you want to clean something
up, it writes a script for you to read and run yourself.

[installory.app](https://installory.app/) ·
[Privacy](https://installory.app/privacy/) ·
[Support](https://installory.app/support/) · Free · [MIT](LICENSE)

![Installory's Home screen with sample data: 49 tools with 4 duplicates, 3 problems in AI tools, 1 API key in AI tool settings, and 434.9 MB that can be freed](files/screenshots/main-window.png)

## What it does

### Checks your AI setup

- **MCP servers** in Claude Code, Claude Desktop, Cursor, VS Code, Codex,
  opencode, Gemini CLI and Windsurf, for your account and per project. Points
  out the same server set up differently in two places, servers whose program is
  missing, servers that connect over the internet, and servers that are turned
  off.
- **API keys and passwords** written in plain text in those settings. You see
  the key's name and file, and at most the first 4 characters of its value. It
  recognizes common names and formats, so it can miss one, and it doesn't
  search your project code or `.env` files.
- **Instruction files** your agents load into every conversation: `CLAUDE.md`,
  `CLAUDE.local.md`, `AGENTS.md`, `GEMINI.md`, Cursor rules, GitHub Copilot
  instructions and Windsurf rules. Points out broken links, very large files,
  the older `.cursorrules` file, and projects whose `AGENTS.md` Claude Code
  does not read.
- **Permissions and hooks**: settings in Claude Code and Codex that let an agent
  run commands without asking, and commands that Claude Code hooks run by
  themselves.

Each finding says what it means, suggests a fix, and has a prompt you can copy
for your AI assistant.

![The AI Setup screen with sample data: a password written in a server's settings, a server set up differently in two places, and a broad permission](files/screenshots/app-store/3-ai-setup-top.png)

### Shows what's installed

- One searchable list of Homebrew formulae and casks, pip, pipx, uv tools, npm,
  Cargo, RubyGems and Mac App Store apps, plus agent skills, AI command-line
  tools, and VS Code and Cursor extensions.
- **Short descriptions** for about 33,000 Homebrew, Python and npm packages,
  bundled with the app. Most are the package authors' own words. For other
  packages it uses the package's own description when it has one, or a general
  line such as "A Ruby gem."
- **Install History**, off by default, looks in your shell history and in Claude
  Code, Codex and opencode sessions for the command that installed each tool.
  It can't find one for every tool.
- Duplicates across package managers, what depends on what, sizes, and projects
  you haven't touched in a while.
- Hide, pin and annotate packages, take snapshots and see what changed, save
  your setup to a file and compare it with another Mac, and export to CSV,
  Markdown or JSON.

### Helps you clean up

- Each package is marked **probably fine to remove**, **remove with care** or
  **leave alone**, with the reason.
- **Could free up** lists the biggest packages that are probably fine to remove,
  up to five.
- You get **a script to read and run yourself**. Installory never runs it. Save
  it and run it with `bash`, or use the Copy button and paste it into Terminal;
  "How to run this" in the app shows both. If a step fails, the others still run
  and the script lists what failed.
- A bigger cleanup saves a snapshot first and offers a script that reinstalls
  what it can.
- **Ask your AI assistant** copies a ready-made prompt about a package, a
  duplicate or a cleanup. Every prompt asks the assistant to explain each
  command and wait for your OK. Installory only puts the text on your clipboard.

A cleanup script looks like this (shortened):

```bash
(
failed=()

# === Homebrew Formulae ===
export HOMEBREW_NO_AUTOREMOVE=1
echo "→ /opt/homebrew/bin/brew uninstall --formula ripgrep"
/opt/homebrew/bin/brew uninstall --formula ripgrep
[ $? -eq 0 ] || failed+=(ripgrep)

if [ ${#failed[@]} -gt 0 ]; then
  echo "These steps failed:" >&2
  ...
fi
)
```

### What "probably fine to remove" means

It means Installory found nothing else on your Mac that depends on the package,
it isn't on the app's lists of tools that others often rely on, and there is a
normal command to uninstall it. Apps installed with Homebrew are never marked
this way, because only you know whether you still open them.

It does **not** mean you don't use it. Installory can't see:

- whether you, your scripts or your projects still use a tool;
- tools in folders you haven't allowed, or that it doesn't read, such as apps
  you dragged in from a website;
- package managers it doesn't know, such as conda, and Python packages installed
  with `pip install --user`.

Read the script before you run it. A reinstall can bring back a newer version,
and it doesn't bring back a tool's settings or an agent skill.

### What it opens

It asks for your home folder, read only, and separately for Homebrew's folder,
which is usually outside it. In your home folder it opens package folders, AI
tool settings and editor extensions, and it looks at names, dates and sizes in
your other folders to find projects. In a project it reads AI settings,
instruction files and the list of Python packages. It skips Documents, Desktop,
Downloads, Pictures, Movies, Music, most of Library, cloud folders such as
Dropbox and iCloud Drive, and folders that hold keys, such as `.ssh`. **If you
keep projects in Documents or Desktop, add that folder yourself.**

macOS gives the app access to the whole home folder, so this is a rule in
Installory's code, not a limit macOS enforces.

## Safety guarantees

- **Read-only scanning:** Installory never installs, removes, or changes software.
- **No command execution:** production code contains no subprocess calls.
  Cleanup, restore and reinstall scripts are text for you to review and run
  yourself; Installory never runs them.
- **No runtime network:** package descriptions are bundled with the app. Links
  in Settings open in your browser; the system rating prompt is the only thing
  the app itself may send.
- **Sandboxed access:** external folders require user-granted, read-only,
  security-scoped bookmarks. Read-write access applies only to a destination the
  user selects in a Save panel.
- **AI tool settings stay private:** from `~/.claude.json`, Installory keeps
  only MCP server entries. It never keeps or shows the sign-in, account,
  history or other data stored in that file.
- **Secrets are masked when a file is read:** API keys, tokens and passwords that
  Installory recognizes in AI tool settings are cut to four characters at most
  before anything is shown, exported or put in a copied prompt. It goes by
  common names and formats, so an unusual one can be missed.
- **Install History stays on your Mac:** it is off by default. It stores the
  install command, its time and folder, and the AI session's title if it has one,
  but not the rest of the line or your messages. Secrets it recognizes are removed
  first.

CI checks the source and the built app for code that runs programs, uses the
network or changes files, and for extra permissions, with
`scripts/check-invariants.sh`. It is a tripwire, not a proof. See
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the pieces fit together.

## Build and test

Installory runs on macOS 14 or newer. Building requires Xcode 16.3 or newer on a
macOS release supported by that Xcode, plus
[XcodeGen](https://github.com/yonaskolb/XcodeGen):

```bash
brew install xcodegen
./scripts/regenerate-xcode.sh
open Installory.xcodeproj
```

Select a Development Team in Xcode before running the app. The generated
`Installory.xcodeproj` is intentionally ignored; `project.yml` is the source of
truth and must be regenerated after app-target files are added, moved, or
renamed.

Run the Core suite without Xcode:

```bash
cd Installory
swift test --no-parallel
```

Keep `--no-parallel`: some tests measure time, and fail on a busy machine when
everything runs at once. CI runs XCTest and Swift Testing separately with
`swift test --no-parallel --disable-swift-testing` and
`swift test --no-parallel --disable-xctest`.

Run the app suite without signing:

```bash
./scripts/regenerate-xcode.sh
xcodebuild \
  -project Installory.xcodeproj \
  -scheme Installory \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  test
```

Check the product invariants:

```bash
./scripts/check-invariants.sh
```

Add `--binary <path to Installory.app>` to also check what a built app imports,
links and embeds. `./scripts/check-invariants-selftest.sh` tests the check itself
and also runs on Linux.

The bundled descriptions have their own
[maintenance runbook](scripts/generate-descriptions/README.md). Test that tool
with:

```bash
python3 -m unittest discover -s scripts/generate-descriptions/tests -p 'test_*.py'
```

## Structure

- `Installory/` — standalone Swift package (`InstalloryCore`) containing
  scanners, models, persistence, install history, the AI setup audit
  (`AgentConfig/`), checkup and prompt building (`Guidance/`), snapshots,
  exports, and script generation.
- `App/Sources/` — SwiftUI shell and `AppCoordinator` integration layer.
- `App/Resources/` — app assets, privacy manifest, legal notices, and bundled
  descriptions.
- `project.yml` — XcodeGen source of truth.
- `.github/workflows/test.yml` — script, description, Core, app, Release-build
  and invariant checks.
- `docs/` — [architecture](docs/ARCHITECTURE.md) and the
  [App Store listing draft](docs/app-store-listing.md).

The only package dependency is GRDB 7.10. `Installory/Package.resolved` holds the
exact version, and `regenerate-xcode.sh` hands it to the app project too. New
scanners must remain filesystem-only; managers that require executing a command
are deliberate gaps.

### Notes for contributors

- Use `UserHome.directory` for the user's home folder, never
  `FileManager.default.homeDirectoryForCurrentUser` or `NSHomeDirectory()`.
  Inside the App Sandbox those return the app container
  (`~/Library/Containers/<bundle-id>/Data`), so scanners silently find nothing.

## Release

1.6.1 is the version on the App Store. This README describes the code on `main`,
which can be ahead of it. Release notes, the App Review note and the release
checklist are in [RELEASE.md](RELEASE.md). Old audits and plans live in Git
history rather than the working tree.

## License

Installory is available under the [MIT License](LICENSE). Bundled dependency and
asset notices are in `App/Resources/ThirdPartyNotices.txt`.
