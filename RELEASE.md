# Installory releases

## DRAFT, not released: 1.6.2

Status: **not released.** `project.yml` and `App/Info.plist` still say 1.6.1
(13), and the App Store has 1.6.1. This section collects the text for the next
version. Before using it, check every line against what was actually merged.

### What's New (draft, for App Store Connect)

The App Store limit is 4,000 characters.

---

This update is about advice you can rely on. Installory is more careful about what it calls removable, and clearer about what it can't see.

• More careful verdicts: tools that manage your Node, Python or Ruby versions, packages used by a project, and tools your AI tools start are no longer suggested for removal. The green label now says "Probably fine to remove", because only you know what you still use.
• Cleanup scripts: if a step fails, the script now really says so at the end. In 1.6.1 it could print "Done" after an error. Removing one Homebrew package no longer lets Homebrew remove others along with it.
• Restore scripts carry on after an error and list what they couldn't put back.
• Finds more: pipx tools in their usual Mac folder, and npm packages from more Node version managers.
• AI Setup finds more risky permissions and more kinds of keys, raises fewer false alarms, and says when it couldn't read a settings file.
• Install History recognizes more install commands and keeps what it found after your AI tools delete old sessions.
• Sample data stays separate from your real Mac.
• Text is easier to read in light mode, and more buttons have VoiceOver labels.

If you removed something with a 1.6.1 script and it said "Done", scan again to see whether it is really gone.

---

### Listing changes for 1.6.2

The description can only change together with a new version. Old and new text
are in [docs/app-store-listing.md](docs/app-store-listing.md), section "Changes
for 1.6.2". In short: "safe to remove" becomes "probably fine to remove",
"plain-English description" becomes "short description", and the line about
"the removals that free the most space" now says what the app does.

### Checklist for 1.6.2

1. Merge the fixes with green CI. This is the first run of the new CI steps (the
   self-test on macOS, the locked GRDB check, the project file check), so expect
   to look at them.
2. Reread the What's New text above against the merged changes. Remove any line
   that didn't make it.
3. Pick the version and build number (build 13 is used), change them in
   `project.yml` and `App/Info.plist`, and run `./scripts/regenerate-xcode.sh`.
4. In a signed build with a real home folder: run a cleanup script and its restore
   script on a package you don't need, once with a step that fails, and check that
   the failure is listed.
5. Check that the verdict wording is the same in the list, the detail page, Home,
   the copied prompts and VoiceOver.
6. Retake the App Store screenshots with sample data. The current ones show the
   old "safe" wording and an example Python package marked safe.
7. Paste the new description and What's New, then follow the release checklist
   used for 1.6.0 and 1.6.1 below.
8. After it is live: update the website, tag the commit, publish the GitHub
   release, and move this section under "Shipped".

## Shipped: 1.6.1 (build 13, 2026-11-24)

Status: the nine fix PRs from the November 2026 review are merged to `main`
(Installory#12 to #20), versioned 1.6.1 (13) in `project.yml` and
`App/Info.plist`, and live on the Mac App Store since 2026-11-24. This is the
current version.

Listing changes for this version are in
[docs/app-store-listing.md](docs/app-store-listing.md): the description drops
the "AGENTS.md files Claude Code won't read" line and says up to 4 characters
of a key are shown; the keyword `developer` becomes `secrets`. The website
was checked again on 2026-12-25. Its text about masked keys matches 1.6.1. The
home page FAQ, support page and privacy policy still say Installory looks inside
`~/Documents`, which 1.6.1 stopped doing, and the privacy policy doesn't list
`~/.codex/archived_sessions/`, which Install History reads.

Known mistake in the text below: "if one step fails, the rest still run and the
script lists what failed" was not true in 1.6.1. The rest ran, but the failure
usually wasn't listed.

### What's New (paste into App Store Connect)

Paste the text between the rules. 1,091 characters; the App Store limit
is 4,000.

---

This update makes cleanup advice safer and the AI setup check more accurate.

• Safer verdicts: Python libraries that other packages need, and runtimes your other tools run on (Node, Ruby, pyenv, uv, pipx), are no longer marked safe to remove. Python packages Homebrew installed are left to Homebrew.
• Apps installed with Homebrew (casks) now show up.
• When macOS doesn't let Installory read a folder, it says so instead of showing the folder as empty.
• API keys are caught in more places, and Install History no longer saves the first message of an AI session. History saved by older versions is cleaned up.
• Installory no longer looks inside Documents, Desktop, Downloads, Pictures, Library and your other personal folders when it looks for projects.
• Keeps up with the current Claude Code, Codex and opencode file formats.
• Safer cleanup scripts: if one step fails, the rest still run and the script lists what failed. Names that could be misread as options are left for you to remove by hand.
• Clearer wording, VoiceOver labels for Pin and Hide, and sample data now opens on Home.

---

## Shipped: 1.6.0 (build 12, 2026-10-09)

Status: merged to `main` (PR #5), versioned 1.6.0 (12), approved and live on
the Mac App Store from 2026-10-09 until 1.6.1 replaced it on 2026-11-24. The signed, sandboxed home-folder check
was done on 2026-10-07 before submission.

Website: installory.app was rebuilt for 1.6 and deployed on 2026-10-07
(installory-website PR #2).

Do not upload a local unsigned or ad-hoc QA archive. Create a fresh distribution
archive from the merged, clean `main` branch.

### What's New (as shipped)

Kept for the record; the line "never the value" was inexact (up to 4
characters are shown) and is corrected in the 1.6.1 text and listing.

---

Know what's on your Mac, and what your AI put there.

• Home checkup: four plain rows for installed tools, AI tools, API keys left in plain text, and space.
• AI Setup: your MCP servers across Claude Code, Claude Desktop, Cursor, VS Code, Codex and opencode, your CLAUDE.md, AGENTS.md and rules files, and agent permissions and hooks, with plain-English fixes.
• Finds API keys written in plain text in AI tool settings. Shows the key name and file, never the value.
• Ask your AI assistant: copy a ready-made prompt about a package, duplicate, cleanup or finding. Copy My Setup gives your assistant a summary of your tools.
• A new first-run guide that asks for your home folder (read only) and explains what Installory opens.
• Install History is much faster with large AI session histories.
• Safer cleanup scripts with a "How to run this" note.
• Fixes: tools in your home folder are now found correctly, Command-F focuses search, plus layout and VoiceOver fixes.

If you used Install History before, Installory may ask once for your home folder.

---

### App Review note (1.6.0 and 1.6.1)

Installory is a read-only inventory app with no networking code of its own. It scans only folders
explicitly granted by the user through read-only security-scoped bookmarks. It
never executes generated cleanup or reinstall scripts. The user-selected
read-write entitlement is used only when the user explicitly chooses an export
or generated-script destination through a Save panel. The app contains no
networking code and runs no subprocesses.

New in this version: the AI Setup check reads configuration files of AI coding
tools (for example `~/.claude.json`, `~/.claude/settings.json`,
`~/.codex/config.toml`, `~/.cursor/mcp.json`, and project `.mcp.json` and
`CLAUDE.md` / `AGENTS.md` files), only inside folders the user has granted.
From `~/.claude.json` it keeps only the MCP server entries; it never keeps or
displays sign-in or account data from that file. Secret-looking values (API
keys, tokens, passwords) are masked as soon as a file is read and are never
stored, exported, or included in copied text. Nothing is transmitted.

"Ask your AI assistant" and "Copy My Setup" only place text on the clipboard
for the user to paste. Installory does not contact any AI service.

Install history is off by default and requires the home-folder grant. When
enabled, it reads shell history and local agent-session logs (Claude Code,
Codex, and opencode) on-device, and every record is redacted before it is
stored.

Project-workspace scanning walks only folders the user has explicitly granted
read-only access to and never modifies them.

Reviewers can choose "Explore with Sample Data" during onboarding to evaluate
the app without granting filesystem access.

### Release checklist (used for 1.6.0 and 1.6.1)

1. Done: version `1.6.1`, build `13` in `project.yml` and `App/Info.plist`
   (build numbers cannot be reused; 1.6.0 used 12). Bundle identifier `app.installory.mac` and
   `ITSAppUsesNonExemptEncryption: false` unchanged. Run
   `./scripts/regenerate-xcode.sh` after pulling.
2. Refresh the description corpus from fresh API responses using its
   [runbook](scripts/generate-descriptions/README.md). If it changes, rerun every
   verification gate.
3. Run the Core and app commands in [README.md](README.md), the description-tool
   tests, `scripts/check-invariants.sh`, and an unsigned Release build, then
   `scripts/check-invariants.sh --binary` on that build. Require a
   clean worktree and green pull-request CI before merging to `main`.
4. Hands-on check of the new surfaces with a real home-folder grant in a signed,
   sandboxed build: onboarding, Home checkup, AI Setup findings (including a
   masked secret), every "Copy Prompt" menu item, Copy My Setup, and the
   "How to run this" section of a cleanup script. Check Command-F (see Known
   advisories).
5. Upload the five 2880×1800 screenshots in `files/screenshots/app-store/`
   (rendered from sample data; the sample-data banner is visible). Pick the
   subtitle, promotional text and keywords from
   [docs/app-store-listing.md](docs/app-store-listing.md).
6. From updated `main`, select the owner Apple Developer Team with managed
   distribution signing. Do not commit a personal team identifier.
7. Select Any Mac / Generic Mac, choose Product → Archive, and confirm version,
   build, bundle identifier, `arm64` and `x86_64`, sandbox entitlements,
   `PrivacyInfo.xcprivacy`, `ThirdPartyNotices.txt`, the icon, and
   `descriptions.json` in Organizer.
8. Run Validate App, then choose Distribute App → App Store Connect → Upload.
   Resolve any signing or App Store Connect validation finding before upload.
9. In App Store Connect, create the new macOS version, attach the new build,
   paste the 1.6.1 What's New at the top of this file and the App Review note,
   keep App Privacy at
   **Data Not Collected**, and answer export compliance consistently with the
   Info property-list declaration.
10. Owner step: submit for review and choose the intended manual or automatic
    release mode.

After release, tag the shipped commit, publish the same notes in the GitHub
release, and move this section under "Shipped". Then reread the website's FAQ,
support and privacy pages against the What's New text, and change them through
the website repository's own reviewed deploy.
The homepage paraphrases app text (checkup rows, AI Setup findings, the copied
prompt, cleanup script format) and the privacy policy lists every file the app
reads, so update the website whenever those change in the app.

### Known advisories

- **Upgraders with Install History on may be asked for the home folder once.**
  1.5.0 checked the home grant against the sandbox container, so a 1.5.0
  grant may not cover the real home folder. The stored toggle is left on;
  Settings → Privacy shows "Paused: Installory needs read access to your home
  folder" with a Grant button, and AI Installed / package details say access
  is needed, until the user allows the real home folder.
- **Scans take longer with a home grant.** The AI setup audit runs inside the
  scan, before install history, so the scanning indicator stays on while it
  reads AI tool settings. Fine for typical setups; revisit if reports say
  scans feel slow.
- **Command-F search focus: fixed, verify by hand.** 1.5.0 shipped with
  Command-F not focusing the SwiftUI search field. This release adds an
  Edit → Find Packages command (Command-F) that focuses the visible search
  field. Confirm it in the Release build on List, Table, and the other
  searchable screens before submitting.
- **App Store rating prompt.** The app now asks for a rating after a positive
  scan, at most once per version, never in sample-data mode or during
  onboarding, and only after a scan the user started (never the automatic
  launch scan) in which no package manager failed. This uses the system
  `requestReview` API, which may contact the App Store; Installory itself
  makes no network calls. This is why copy says "never sends your data
  anywhere" rather than "never connects to the internet".

## Shipped: 1.5.0 (build 11, Aug 2026)

1.5.0 mapped the AI agent setup and added cleanup with less risk:

- Home dashboard with packages tracked, measured payload, safe to free up, AI
  installs this week, review candidates, duplicates, and broken skills.
- Removal-safety verdicts per package from reverse-dependency and orphan
  analysis.
- Restore points before bulk cleanup with a restore script, and Move-to-Trash
  for file-backed items.
- Free-up-space bundle and stale project workspaces from granted folders.
- Inventory of agent skills, agent CLIs (Claude Code, Codex, opencode, Cursor),
  and VS Code and Cursor extensions.
- Provenance from Claude Code, Codex, and opencode session records.
- Reverse-dependency tree, hide/pin/annotate, baseline compare with change
  detection and reinstall scripts, and plain-English descriptions for every
  package.

Known advisory at ship time: Command-F did not focus the search field
(addressed in the next release).
