# App Store listing (1.6.2)

Text for App Store Connect. Chosen by the owner on 2026-10-07 for 1.6.0;
1.6.1 corrected three description lines and one keyword (November 2026 review);
1.6.2 changes six description lines (listed under "Changes in 1.6.2"). Character
counts are what App Store Connect counts (Python `len()` on the exact text).

## Name (limit 30)

`Installory` (10). Unchanged.

## Subtitle (limit 30)

`Check your AI coding setup` (26)

Subtitle words are indexed, so they are not repeated in the keywords.

## Promotional text (limit 170)

Can be changed at any time without a new build. 160 characters.

```
Know what's on your Mac, and what your AI put there. Check your MCP servers, agent rules and permissions, find API keys left in plain text, and clean up safely.
```

## Description (limit 4000)

2,489 characters. Only the first three lines show before "more", so they
carry the pitch.

```
Know what's on your Mac, and what your AI put there.

Installory shows what your AI coding tools installed, checks their settings for problems, and helps you decide what to clean up. It only looks. It never changes anything.

A CHECKUP IN PLAIN ENGLISH
Home sums up your Mac in four rows: installed tools, AI tools, API keys left in plain text, and disk space. Each row says whether it looks good or is worth a look, and what to do next.

CHECK YOUR AI SETUP
• MCP servers from Claude Code, Claude Desktop, Cursor, VS Code, Codex, opencode, Gemini CLI and Windsurf, in one list. See which ones are set up differently in two places, are missing their program, or connect over the internet.
• Instruction files your agents read in every conversation, like CLAUDE.md and AGENTS.md.
• Permissions in Claude Code and Codex, and Claude Code hooks, that let an agent run commands without asking you.
• API keys and passwords written into AI tool settings. You see the key name and file, and at most the first 4 characters of the value.

SEE WHAT YOUR AI INSTALLED
• Homebrew, pip, pipx, uv, npm, Cargo, RubyGems, Mac App Store apps, agent skills, AI command-line tools, and VS Code and Cursor extensions in one searchable list, with short descriptions.
• Optional Install History looks for the terminal command or AI session that installed each tool. It can't find every one. Off until you turn it on, and it stays on your Mac.

CLEAN UP WITHOUT THE FEAR
• Every package is marked probably fine to remove, remove with care, or leave alone, with the reason. Installory can't tell whether you still use it, so the choice stays yours.
• Find duplicates, tools you may not use, and the removals that free the most space.
• You get a plain script with a "How to run this" note. Read it, and run it only if you want to. A bigger cleanup saves a snapshot first, and offers a script that reinstalls what it can.

ASK YOUR AI ASSISTANT
Copy a ready-made prompt for Claude Code, Codex or any assistant about a package, a duplicate or a finding. Every prompt asks the assistant to explain each step and wait for your OK. Copy My Setup gives your assistant a short summary of your tools.

HOW IT STAYS SAFE
• Reads only the folders you allow, with read-only access.
• Never installs, removes or changes software, and never runs commands.
• No internet code of its own, no account, no tracking.
• Try it first with sample data, no folder access needed.

Free and open source (MIT). Requires macOS 14 or later.
```

## Keywords (limit 100)

`mcp,homebrew,brew,uninstall,cleanup,secrets,agent,npm,pip,python,packages,disk,space,terminal` (93)

1.6.1 swaps `developer` for `secrets`: the Developer Tools category already
covers "developer", and `secrets` names something the app finds.

No other companies' product names (Claude, Codex, Cursor): Apple discourages
trademarks in keywords and it can cause a rejection. The description names
those tools where it describes what the app reads, which is allowed.

## Changes in 1.6.2

The description above already has these six changes. A description can only
change with a new version, so the App Store shows the old lines until 1.6.2 is
approved.

1. Line 3 of the description.
   - Old: "and tells you what's safe to clean up."
   - New: "and helps you decide what to clean up."
2. SEE WHAT YOUR AI INSTALLED, first line.
   - Old: "in one searchable list, each with a plain-English description."
   - New: "in one searchable list, with short descriptions."
3. SEE WHAT YOUR AI INSTALLED, second line.
   - Old: "Optional Install History matches tools to the terminal command or AI
     session that installed them. Off until you turn it on, and it stays on your
     Mac."
   - New: "Optional Install History looks for the terminal command or AI session
     that installed each tool. It can't find every one. Off until you turn it on,
     and it stays on your Mac."
4. CLEAN UP WITHOUT THE FEAR, first line.
   - Old: "Every package is marked safe to remove, remove with care, or leave
     alone."
   - New: "Every package is marked probably fine to remove, remove with care, or
     leave alone, with the reason. Installory can't tell whether you still use it,
     so the choice stays yours."
5. CHECK YOUR AI SETUP, first line.
   - Old: "Cursor, VS Code, Codex and opencode, in one list."
   - New: "Cursor, VS Code, Codex, opencode, Gemini CLI and Windsurf, in one list."
6. CLEAN UP WITHOUT THE FEAR, third line.
   - Old: "A bigger cleanup saves a restore point first."
   - New: "A bigger cleanup saves a snapshot first, and offers a script that
     reinstalls what it can."

Screenshot 5's caption changes from "Know what's safe to remove, then you decide"
to "See what you could remove, then you decide". "The removals that free the most
space" stays: the list is sorted by size. All five were retaken from the 1.6.2
build on 2026-12-29; the old ones showed the "safe" wording and an example Python
package marked safe.

## What's New in 1.6.2

Same text as in [RELEASE.md](../RELEASE.md). 1,150 characters.

## Categories

- Primary: Developer Tools.
- Secondary: Utilities.

## Accessibility labels

On 2026-12-25 the store page said that no accessibility features were declared.
Check **Dark Interface** and **Reduced Motion** once by hand in the current app,
then declare them. Declare VoiceOver only after a full VoiceOver pass of the common tasks
(labels exist and the AI Setup accessibility crash is fixed, but no end-to-end
VoiceOver test has been done).

## Screenshots (2880×1800, in this order)

Files are in `files/screenshots/app-store/`, rendered from sample data.

| Order | File | Caption |
|---|---|---|
| 1 | `1-home.png` | Know what's on your Mac, and what your AI put there |
| 2 | `3-ai-setup-top.png` | Find API keys left in plain text, safely masked |
| 3 | `2-ai-setup-mcp.png` | See every MCP server your AI tools use |
| 4 | `4-detail.png` | See what your AI assistant installed |
| 5 | `5-safe-remove.png` | See what you could remove, then you decide |

On 2026-12-25 the store page showed the MCP server picture second and the API key
picture third. The order above is the intended one; the key picture is easier to
understand.

The sample-data banner is visible in some screenshots; App Review generally
accepts sample data.
