#!/usr/bin/env python3
"""
Installory descriptions corpus generator.

Fetches one-line package descriptions from:
  - Homebrew formulae and casks  (bulk API — two requests total)
  - PyPI top packages            (seed list from hugovk/top-pypi-packages)
  - npm popular packages         (seed list from seeds/npm-seed-list.json)

Output: ../../App/Resources/descriptions.json

Usage:
  python3 generate.py                  full run (all registries, all packages)
  python3 generate.py --check          validate without replacing the corpus
  python3 generate.py --limit 500 --output /tmp/descriptions.json
  python3 generate.py --no-pip --output /tmp/descriptions.json
  python3 generate.py --clean-existing    re-clean the current file, no network

Partial runs (`--limit` or `--no-*`) never overwrite the production corpus by
default. Direct them to an explicit scratch `--output`, use `--check`, or pass
the intentionally unsafe `--allow-partial` override.

The script is resumable: per-package responses are cached in .cache/ and
reused on re-runs. Interrupt at any time — the next run picks up where
this one left off.

Seed lists (the package names to fetch) are committed in seeds/. If an
upstream seed source fails, the committed list is the fallback, ensuring
reproducible re-runs on air-gapped or rate-limited machines.

Requires Python 3.9+. No third-party dependencies (stdlib only).
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
OUTPUT = REPO_ROOT / "App" / "Resources" / "descriptions.json"
CACHE_DIR = SCRIPT_DIR / ".cache"
SEEDS_DIR = SCRIPT_DIR / "seeds"

MAX_DESC_LEN = 200  # Characters; longer descriptions are truncated with "…"

MANAGER_PREFIXES = ("brew", "brewCask", "pip", "npm")

# A full production generation must remain plausibly complete even when there is
# no prior corpus to compare against. They are intentionally conservative;
# last-good retention below provides the tighter release-to-release guard.
PRODUCTION_MIN_COUNTS = {
    "brew": 6_000,
    "brewCask": 3_500,
    "pip": 800,
    "npm": 200,
}

# Also protect against regressions relative to the checked-in last-good corpus.
# A single full run may lose at most 20% of any manager's descriptions.
LAST_GOOD_RETENTION = 0.80


class CorpusValidationError(ValueError):
    """Raised when generated output is unsafe or internally inconsistent."""

# ---------------------------------------------------------------------------
# Hardcoded npm fallback seed
# Used only when seeds/npm-seed-list.json is absent AND the npm search API
# is unreachable. Covers the most depended-upon packages as of 2026-05.
# ---------------------------------------------------------------------------

_NPM_HARDCODED_SEED: list[str] = [
    # Core utilities
    "lodash", "underscore", "ramda", "immer", "immutable",
    "rxjs", "async", "bluebird", "p-limit", "p-queue",
    # HTTP / networking
    "axios", "node-fetch", "got", "superagent", "ky",
    "cors", "helmet", "compression", "cookie-parser", "socket.io", "ws",
    # React ecosystem
    "react", "react-dom", "react-router", "react-router-dom",
    "redux", "react-redux", "@reduxjs/toolkit", "mobx", "zustand",
    "@testing-library/react", "react-query", "swr",
    # Meta-frameworks
    "next", "gatsby", "nuxt", "svelte", "@sveltejs/kit",
    # Vue / Angular
    "vue", "vuex", "vue-router", "@angular/core",
    # Build tools
    "webpack", "rollup", "parcel", "vite", "esbuild", "turbo", "nx", "lerna",
    # Babel
    "@babel/core", "@babel/preset-env", "@babel/preset-react",
    # TypeScript
    "typescript", "ts-node", "tsx",
    "@types/node", "@types/react", "@types/lodash",
    # Testing
    "jest", "vitest", "mocha", "chai", "jasmine",
    "cypress", "puppeteer", "playwright", "@playwright/test",
    "@testing-library/react",
    # Linting / formatting
    "eslint", "prettier", "stylelint",
    # Database / ORM
    "mongoose", "sequelize", "knex", "prisma", "typeorm",
    "pg", "mysql2", "sqlite3", "better-sqlite3", "redis", "ioredis",
    # Auth / security
    "jsonwebtoken", "passport", "bcrypt", "bcryptjs",
    # Validation
    "joi", "yup", "zod", "ajv",
    # CLI
    "commander", "yargs", "minimist", "inquirer",
    "chalk", "ora", "cli-progress", "boxen",
    # File system
    "glob", "rimraf", "mkdirp", "fs-extra", "chokidar",
    # Process management
    "nodemon", "pm2", "concurrently", "npm-run-all", "cross-env",
    # Date / time
    "moment", "dayjs", "date-fns", "luxon",
    # ID generation
    "uuid", "nanoid", "shortid",
    # Config / env
    "dotenv", "config", "convict",
    # Logging
    "winston", "pino", "morgan", "debug",
    # Web scraping / parsing
    "cheerio", "jsdom",
    # GraphQL
    "graphql", "@apollo/client", "apollo-server",
    # Misc
    "sharp", "nodemailer", "stripe", "aws-sdk",
    "tailwindcss", "sass", "postcss", "autoprefixer",
    "semver", "normalize-url", "husky", "lint-staged",
]

# The registry search API requires a real search term; `text=*` now returns 400.
# These deterministic terms span the major npm ecosystems while keeping refreshes
# bounded. Search results are popularity-weighted, paged at the documented API
# maximum, deduplicated across terms, and appended to committed seeds in stable
# lexical order.
_NPM_SEARCH_QUERIES: tuple[str, ...] = (
    "javascript",
    "typescript",
    "node",
    "react",
    "vue",
    "angular",
    "svelte",
    "web",
    "server",
    "cli",
    "testing",
    "build",
    "database",
    "http",
    "graphql",
    "css",
    "security",
    "validation",
    "logging",
)
_NPM_SEARCH_PAGE_SIZE = 250
_NPM_SEARCH_MAX_PAGES_PER_QUERY = 2
_NPM_SEARCH_MAX_NEW_NAMES = 5_000
_NPM_SEARCH_DELAY_SECONDS = 0.25

# ---------------------------------------------------------------------------
# Normalization
# ---------------------------------------------------------------------------

def normalize_pip(name: str) -> str:
    """PEP 503: lowercase then collapse runs of [-_.] to a single hyphen."""
    return re.sub(r"[-_.]+", "-", name.lower())


def normalize_npm(name: str) -> str:
    """npm names are already lowercase; just lowercase defensively."""
    return name.lower()

# ---------------------------------------------------------------------------
# HTTP helpers
# ---------------------------------------------------------------------------

_UA = "Installory-description-generator/1.0 (https://github.com/william-ricchiuti/Installory)"


def _get(url: str, retries: int = 3) -> bytes:
    """Fetch URL bytes with exponential-backoff retries. Raises on final failure."""
    for attempt in range(retries):
        try:
            req = urllib.request.Request(
                url,
                headers={"User-Agent": _UA, "Accept": "application/json"},
            )
            with urllib.request.urlopen(req, timeout=30) as resp:
                return resp.read()
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                raise  # permanent; don't retry
            if attempt == retries - 1:
                raise
            time.sleep(1.5 ** attempt)
        except Exception:
            if attempt == retries - 1:
                raise
            time.sleep(1.5 ** attempt)
    raise RuntimeError("unreachable")


def fetch_json(url: str) -> object:
    return json.loads(_get(url))


def truncate(text: str) -> str:
    """Trim to MAX_DESC_LEN at a word boundary, appending an ellipsis if cut."""
    text = (text or "").strip()
    if len(text) > MAX_DESC_LEN:
        cut = text[:MAX_DESC_LEN]
        if not text[MAX_DESC_LEN].isspace() and " " in cut:
            cut = cut.rsplit(None, 1)[0]
        text = cut.rstrip(" ,;:-") + "…"
    return text

# ---------------------------------------------------------------------------
# Cleaning
#
# npm fills a missing description with the start of the README, and some PyPI
# summaries are template text. Without this step the app shows badge links, raw
# HTML and "Add your description here" as if they described the package. An
# entry that has nothing useful left is dropped: the app then shows its own
# generic line, which is better than a fragment.
# ---------------------------------------------------------------------------

# Only page-layout tags. `<select>`, `<head>` or `<Scroller>` in a description
# are the subject of the sentence, not markup.
_LAYOUT_TAG = (
    r"</?(?:a|b|br|center|div|em|h[1-6]|i|img|p|picture|source|span|strong|sub|sup)"
    r"(?=[\s/>…]|$)[^>]*(?:>|$)"
)
_IMAGE = r"!\[[^\]]*(?:\](?:\([^)]*(?:\)|$)|\[[^\]]*(?:\]|$))?|$)"
_LINK = r"\[([^\[\]]*)\]\([^)]*(?:\)|$)"
_REFERENCE_LINK = r"\[([^\[\]]*)\]\[[^\]]*(?:\]|$)"
_CONTROL = r"[\x00-\x1f\x7f-\x9f\u2028\u2029]"
# UTF-8 bytes that a publisher's tool stored as separate characters ("â\x80\x99").
_MISREAD_UTF8 = re.compile(r"[\u00c2-\u00f4][\u0080-\u009f][\u0080-\u00bf]*")

# What may never reach the bundled file, whatever produced it.
_FORBIDDEN_MARKUP = re.compile(f"{_LAYOUT_TAG}|!\\[|\\]\\(|{_CONTROL}")

_PLACEHOLDERS = {
    "", "unknown", "fixme", "todo", "tbd", "n/a", "none", "null", "undefined",
    "test", "description", "no description", "package description",
    "add your description here", "your description here", "a short description",
    "a small example package", "my package", "my awesome package", "alias",
    "readme", "placeholder", "coming soon", "wip",
}

# README openings that talk about the README or its tooling, not the package.
_README_BOILERPLATE = re.compile(
    r"^(?:"
    r"this (?:library|project) was generated (?:with|using)\b"
    r"|everything you need to build a svelte (?:library|project)\b"
    r"|to see what versions are currently supported\b"
    r"|(?:check out|read) the (?:new )?(?:docs|documentation)\b"
    r"|docs here\b"
    r"|please see \S+\.md\b"
    r"|the source code and documentation for this package are in\b"
    r"|see (?:the )?[^.]{0,60}\b(?:for more information|docs|documentation|readme)\b"
    r"|getting started\b"
    r"|`?(?:npm|yarn|pnpm|bun) (?:i|install|add)\b"
    r"|\[!(?:warning|note|important|caution|tip)\]"
    r"|import .+ from ['\"]"
    r"|\|"
    r")",
    re.IGNORECASE,
)


def _repair_misread(match: re.Match[str]) -> str:
    try:
        return match.group().encode("latin-1").decode("utf-8")
    except UnicodeError:
        return match.group()


def _is_name_echo(name: str, text: str) -> bool:
    """True when the text only repeats the package name."""
    def words(value: str) -> list[str]:
        return [word for word in re.split(r"[\W_]+", value.lower()) if word]

    spoken, named = words(text), words(name)
    if set(spoken) <= set(named):
        return True
    return "".join(spoken) in {"".join(named), "".join(words(name.rpartition("/")[2]))}


def clean_description(name: str, text: str) -> str:
    """Return a one-line description, or "" when nothing useful is left.

    Deterministic and idempotent: cleaning a cleaned text changes nothing.
    """
    text = _MISREAD_UTF8.sub(_repair_misread, text or "")
    # A text cut by an older version of this script may end mid-word.
    if len(text) == MAX_DESC_LEN + 1 and text.endswith("…") and " " in text:
        text = text.rsplit(None, 1)[0].rstrip(" ,;:-") + "…"

    text = re.sub(r"```.*?(?:```|$)", " ", text, flags=re.DOTALL)
    # Drawn banners: lines made of nothing but symbols.
    lines = re.split(r"[\r\n\u2028\u2029]+", text)
    if len(lines) > 1:
        lines = [line for line in lines if re.search(r"\w", line)]
    text = " ".join(lines)
    text = re.sub(_CONTROL, " ", text)

    text = re.sub(_LAYOUT_TAG, " ", text)
    text = re.sub(_IMAGE, " ", text)
    text = re.sub(_LINK, r"\1", text)
    text = re.sub(_REFERENCE_LINK, r"\1", text)
    text = re.sub(r"[=\-]{4,}", " ", text)
    text = re.sub(r"\*\*(\S(?:[^*]*\S)?)\*\*", r"\1", text)
    text = re.sub(r"\s+", " ", text).strip()
    text = re.sub(r"^(?:(?:>|#{1,6}|[-*•])\s+)+", "", text)
    text = truncate(text)

    if text.lower().strip(" .!…-") in _PLACEHOLDERS:
        return ""
    if _is_name_echo(name, text) or _README_BOILERPLATE.match(text):
        return ""
    if re.fullmatch(r"\S*://\S*", text):
        return ""
    # The app is in English; a text mostly in another script tells its users
    # less than the generic line does.
    letters = [character for character in text if character.isalpha()]
    english = [character for character in letters if character.isascii()]
    if len(english) < 3 or len(english) * 2 < len(letters):
        return ""
    if _FORBIDDEN_MARKUP.search(text):
        return ""
    return text


# Written by hand for tools people often install globally whose registry entry
# is missing or unusable. Used only when the registry gives nothing.
CURATED_DESCRIPTIONS: dict[str, str] = {
    "npm:@anthropic-ai/claude-code": "Anthropic's Claude Code, an AI coding agent that works in your terminal.",
    "npm:@github/copilot": "GitHub Copilot CLI, an AI coding agent for the terminal.",
    "npm:@google/gemini-cli": "Google's Gemini CLI, an AI agent for the terminal.",
    "npm:@infisical/cli": "The Infisical command-line tool, for fetching and managing app secrets.",
    "npm:@modelcontextprotocol/inspector": "A visual tool for testing and debugging MCP servers.",
    "npm:@openai/codex": "OpenAI's Codex CLI, an AI coding agent that runs in your terminal.",
    "npm:@percy/cli": "The Percy command-line tool, for visual testing of websites.",
    "npm:@playwright/mcp": "Lets AI agents control a web browser through Playwright.",
    "npm:@vue/language-server": "The language server that gives code editors Vue support.",
    "npm:bun": "A fast JavaScript runtime, package manager, bundler and test runner.",
    "npm:corepack": "Manages which version of Yarn or pnpm each Node.js project uses.",
    "npm:deno": "A runtime for JavaScript and TypeScript programs.",
    "npm:firebase-tools": "The Firebase command-line tool, for managing and deploying Firebase projects.",
    "npm:json-server": "Runs a fake REST API from a JSON file, for testing and prototypes.",
    "npm:netlify-cli": "The Netlify command-line tool, for building and deploying sites to Netlify.",
    "npm:opencode-ai": "opencode, an open-source AI coding agent for the terminal.",
    "npm:pnpm": "A fast Node.js package manager that saves disk space by sharing packages.",
    "npm:pyright": "Checks Python code for type errors.",
    "npm:serve": "Serves a folder as a website on your own computer.",
    "npm:vercel": "The Vercel command-line tool, for deploying sites and apps to Vercel.",
    "npm:vue-router": "The official router for Vue.js.",
    "npm:vue-tsc": "Checks types in Vue projects from the command line.",
    "npm:wrangler": "The Cloudflare Workers command-line tool, for building and deploying Workers.",
    "npm:yarn": "A package manager for Node.js projects.",
}


def clean_descriptions(
    descriptions: dict[str, str],
    *,
    add_curated: bool = False,
) -> dict[str, str]:
    """Clean the registry-supplied entries.

    A dropped entry falls back to its hand-written text. With `add_curated`,
    hand-written entries the registry run never returned are added too; partial
    runs leave them out so their output only holds what was asked for.

    Homebrew reviews its own descriptions, so those are only made single-line.
    """
    result: dict[str, str] = {}
    for key, text in descriptions.items():
        manager, _, name = key.partition(":")
        if manager in ("brew", "brewCask"):
            cleaned = re.sub(r"\s+", " ", text).strip()
        else:
            cleaned = clean_description(name, text) or CURATED_DESCRIPTIONS.get(key, "")
        if cleaned:
            result[key] = cleaned
    if add_curated:
        for key, text in CURATED_DESCRIPTIONS.items():
            result.setdefault(key, text)
    return result

# ---------------------------------------------------------------------------
# Homebrew
# ---------------------------------------------------------------------------

def fetch_homebrew() -> dict[str, str]:
    result: dict[str, str] = {}

    print("Homebrew: fetching formulae …", flush=True)
    formulae = fetch_json("https://formulae.brew.sh/api/formula.json")
    assert isinstance(formulae, list)
    for item in formulae:
        name = (item.get("name") or "").strip()
        desc = (item.get("desc") or "").strip()
        if name and desc:
            result[f"brew:{name}"] = truncate(desc)
    brew_count = sum(1 for k in result if k.startswith("brew:"))
    print(f"  {brew_count} formulae", flush=True)

    print("Homebrew: fetching casks …", flush=True)
    casks = fetch_json("https://formulae.brew.sh/api/cask.json")
    assert isinstance(casks, list)
    for item in casks:
        token = (item.get("token") or "").strip()
        desc = (item.get("desc") or "").strip()
        if token and desc:
            result[f"brewCask:{token}"] = truncate(desc)
    cask_count = sum(1 for k in result if k.startswith("brewCask:"))
    print(f"  {cask_count} casks", flush=True)

    return result

# ---------------------------------------------------------------------------
# PyPI
# ---------------------------------------------------------------------------

def _load_pypi_seed(limit: int | None) -> list[str]:
    seed_file = SEEDS_DIR / "pypi-seed-list.json"

    if seed_file.exists():
        with open(seed_file) as f:
            names: list[str] = json.load(f)
        print(f"  Using {len(names)} names from seeds/pypi-seed-list.json", flush=True)
    else:
        url = (
            "https://hugovk.github.io/top-pypi-packages/"
            "top-pypi-packages-30-days.min.json"
        )
        try:
            data = fetch_json(url)
            assert isinstance(data, dict) and "rows" in data
            names = [row["project"] for row in data["rows"]]
            SEEDS_DIR.mkdir(parents=True, exist_ok=True)
            with open(seed_file, "w") as f:
                json.dump(names, f, indent=2)
            print(
                f"  Fetched {len(names)} names → seeds/pypi-seed-list.json",
                flush=True,
            )
        except Exception as exc:
            print(
                f"  WARNING: could not fetch PyPI seed list: {exc}",
                file=sys.stderr,
                flush=True,
            )
            names = []

    return names[:limit] if limit is not None else names


def fetch_pypi(limit: int | None) -> dict[str, str]:
    print("PyPI: loading seed list …", flush=True)
    names = _load_pypi_seed(limit)
    if not names:
        print("  No PyPI packages to fetch.", flush=True)
        return {}

    print(f"PyPI: fetching {len(names)} packages …", flush=True)
    cache_dir = CACHE_DIR / "pypi"
    cache_dir.mkdir(parents=True, exist_ok=True)

    result: dict[str, str] = {}
    fetched = cached = failed = 0
    _bad_summaries = {"unknown", "fixme", "todo", "tbd", "n/a", "none", ""}

    for i, name in enumerate(names, 1):
        cache_file = cache_dir / f"{urllib.parse.quote(name, safe='')}.json"
        data: dict | None = None

        if cache_file.exists():
            try:
                with open(cache_file) as f:
                    data = json.load(f)
                cached += 1
            except Exception:
                cache_file.unlink(missing_ok=True)

        if data is None:
            try:
                raw = _get(f"https://pypi.org/pypi/{urllib.parse.quote(name)}/json")
                data = json.loads(raw)
                with open(cache_file, "wb") as f:
                    f.write(raw)
                fetched += 1
                time.sleep(0.12)
            except Exception as exc:
                failed += 1
                if failed <= 10:
                    print(f"  SKIP {name}: {exc}", file=sys.stderr, flush=True)
                continue

        if data:
            summary = ((data.get("info") or {}).get("summary") or "").strip()
            if summary.lower() not in _bad_summaries:
                key = f"pip:{normalize_pip(name)}"
                result[key] = summary

        if i % 500 == 0:
            print(
                f"  … {i}/{len(names)} "
                f"(fetched={fetched}, cached={cached}, failed={failed})",
                flush=True,
            )

    print(
        f"  {len(result)} descriptions "
        f"(fetched={fetched}, cached={cached}, failed={failed})",
        flush=True,
    )
    return result

# ---------------------------------------------------------------------------
# npm
# ---------------------------------------------------------------------------

def _load_npm_seed(limit: int | None) -> list[str]:
    seed_file = SEEDS_DIR / "npm-seed-list.json"

    if seed_file.exists():
        with open(seed_file) as f:
            names: list[str] = json.load(f)
        print(f"  Using {len(names)} names from seeds/npm-seed-list.json", flush=True)
        # Attempt to expand if fewer than 1000 packages in the committed list
        # and no --limit flag is forcing a small run.
        if limit is None and len(names) < 1000:
            names = _try_expand_npm_seed(names, seed_file)
    else:
        print("  seeds/npm-seed-list.json not found; fetching from npm …", flush=True)
        names = _try_expand_npm_seed([], seed_file)

    return names[:limit] if limit is not None else names


def _try_expand_npm_seed(existing: list[str], seed_file: Path) -> list[str]:
    """Try to fetch a larger npm seed list from the registry search API.

    Each curated query fails independently, so a bad response never discards
    existing seeds or results from successful pages. Falls back to the hardcoded
    list only when search yields nothing new. Saves a stable result to seed_file
    so future runs are reproducible.
    """
    fetched_names: list[str] = []
    existing_set: set[str] = set()
    for raw_name in existing:
        if not isinstance(raw_name, str):
            continue
        name = normalize_npm(raw_name.strip())
        if name and name not in existing_set:
            fetched_names.append(name)
            existing_set.add(name)

    discovered: set[str] = set()
    page_size = min(max(_NPM_SEARCH_PAGE_SIZE, 1), 250)
    max_new_names = max(_NPM_SEARCH_MAX_NEW_NAMES, 0)
    reached_bound = False

    print("  Fetching npm seed list from registry search API …", flush=True)
    for query in _NPM_SEARCH_QUERIES:
        for page in range(max(_NPM_SEARCH_MAX_PAGES_PER_QUERY, 0)):
            from_idx = page * page_size
            params = urllib.parse.urlencode(
                (
                    ("text", query),
                    ("size", page_size),
                    ("from", from_idx),
                    ("quality", "0.0"),
                    ("maintenance", "0.0"),
                    ("popularity", "1.0"),
                )
            )
            url = (
                "https://registry.npmjs.org/-/v1/search"
                f"?{params}"
            )
            try:
                data = fetch_json(url)
                if not isinstance(data, dict) or not isinstance(data.get("objects"), list):
                    raise ValueError("response is missing an objects array")
                objects = data["objects"]
            except Exception as exc:
                print(
                    f"  WARNING: npm search query {query!r} at offset "
                    f"{from_idx} failed: {exc}",
                    file=sys.stderr,
                    flush=True,
                )
                break

            if not objects:
                break

            page_names: set[str] = set()
            for obj in objects:
                if not isinstance(obj, dict):
                    continue
                package = obj.get("package")
                if not isinstance(package, dict):
                    continue
                raw_name = package.get("name")
                if not isinstance(raw_name, str):
                    continue
                name = normalize_npm(raw_name.strip())
                if name:
                    page_names.add(name)

            for name in sorted(page_names):
                if name in existing_set or name in discovered:
                    continue
                if len(discovered) >= max_new_names:
                    reached_bound = True
                    break
                discovered.add(name)
                if len(discovered) >= max_new_names:
                    reached_bound = True
                    break

            if reached_bound:
                break

            total = data.get("total")
            consumed = from_idx + len(objects)
            if isinstance(total, int) and not isinstance(total, bool) and consumed >= total:
                break
            if len(objects) < page_size:
                break
            time.sleep(_NPM_SEARCH_DELAY_SECONDS)

        if reached_bound:
            break

    if discovered:
        fetched_names.extend(sorted(discovered))
    else:
        print(
            "  WARNING: npm search produced no new names. "
            "Using the hardcoded fallback seed.",
            file=sys.stderr,
            flush=True,
        )
        fallback_additions = 0
        for raw_name in _NPM_HARDCODED_SEED:
            name = normalize_npm(raw_name.strip())
            if name not in existing_set:
                if fallback_additions >= max_new_names:
                    break
                fetched_names.append(name)
                existing_set.add(name)
                fallback_additions += 1

    print(f"  Fetched {len(fetched_names)} names total.", flush=True)

    if fetched_names:
        seed_file.parent.mkdir(parents=True, exist_ok=True)
        serialized = json.dumps(fetched_names, indent=2) + "\n"
        if not seed_file.exists() or seed_file.read_text(encoding="utf-8") != serialized:
            seed_file.write_text(serialized, encoding="utf-8")
            print(f"  Saved {len(fetched_names)} names → {seed_file.name}", flush=True)

    return fetched_names


def fetch_npm(limit: int | None) -> dict[str, str]:
    print("npm: loading seed list …", flush=True)
    names = _load_npm_seed(limit)
    if not names:
        print("  No npm packages to fetch.", flush=True)
        return {}

    print(f"npm: fetching {len(names)} packages …", flush=True)
    cache_dir = CACHE_DIR / "npm"
    cache_dir.mkdir(parents=True, exist_ok=True)

    result: dict[str, str] = {}
    fetched = cached = failed = 0

    for i, name in enumerate(names, 1):
        # Filesystem-safe cache key: @scope/pkg → AT_scope__pkg
        safe_name = name.replace("@", "AT_").replace("/", "__")
        cache_file = cache_dir / f"{safe_name}.json"
        data: dict | None = None

        if cache_file.exists():
            try:
                with open(cache_file) as f:
                    data = json.load(f)
                cached += 1
            except Exception:
                cache_file.unlink(missing_ok=True)

        if data is None:
            # Scoped packages: @types/node → @types%2Fnode (@ kept, / encoded)
            encoded = urllib.parse.quote(name, safe="@")
            url = f"https://registry.npmjs.org/{encoded}/latest"
            try:
                raw = _get(url)
                data = json.loads(raw)
                with open(cache_file, "wb") as f:
                    f.write(raw)
                fetched += 1
                time.sleep(0.12)
            except Exception as exc:
                failed += 1
                if failed <= 10:
                    print(f"  SKIP {name}: {exc}", file=sys.stderr, flush=True)
                continue

        if data:
            desc = (data.get("description") or "").strip()
            if desc:
                key = f"npm:{normalize_npm(name)}"
                result[key] = desc

        if i % 500 == 0:
            print(
                f"  … {i}/{len(names)} "
                f"(fetched={fetched}, cached={cached}, failed={failed})",
                flush=True,
            )

    print(
        f"  {len(result)} descriptions "
        f"(fetched={fetched}, cached={cached}, failed={failed})",
        flush=True,
    )
    return result

# ---------------------------------------------------------------------------
# Corpus validation and output
# ---------------------------------------------------------------------------


def description_counts(descriptions: dict[str, str]) -> dict[str, int]:
    """Return manager counts after validating every description entry."""
    counts = {manager: 0 for manager in MANAGER_PREFIXES}

    for key, description in descriptions.items():
        if not isinstance(key, str):
            raise CorpusValidationError("description keys must be strings")
        manager, separator, name = key.partition(":")
        if not separator or manager not in counts or not name:
            raise CorpusValidationError(f"invalid description key: {key!r}")
        if not isinstance(description, str) or not description.strip():
            raise CorpusValidationError(f"description for {key!r} must be non-empty text")
        if len(description) > MAX_DESC_LEN + 1:
            raise CorpusValidationError(
                f"description for {key!r} exceeds the {MAX_DESC_LEN}-character limit"
            )
        if manager in ("pip", "npm") and _FORBIDDEN_MARKUP.search(description):
            raise CorpusValidationError(
                f"description for {key!r} contains HTML, a badge, a link or a line break"
            )
        if manager == "pip" and name != normalize_pip(name):
            raise CorpusValidationError(f"pip key is not PEP 503 normalized: {key!r}")
        if manager == "npm" and name != normalize_npm(name):
            raise CorpusValidationError(f"npm key is not lowercase: {key!r}")
        counts[manager] += 1

    return counts


def build_corpus(
    descriptions: dict[str, str],
    *,
    generated: str | None = None,
) -> dict[str, object]:
    """Build a corpus whose declared counts are derived from its keys."""
    return {
        "generated": generated or datetime.now(timezone.utc).isoformat(),
        "counts": description_counts(descriptions),
        "descriptions": descriptions,
    }


def validate_corpus(
    corpus: object,
    *,
    enforce_production_floors: bool = False,
    last_good_counts: dict[str, int] | None = None,
) -> None:
    """Validate schema, key/count consistency, and optional production floors."""
    if not isinstance(corpus, dict):
        raise CorpusValidationError("corpus root must be a JSON object")

    generated = corpus.get("generated")
    counts = corpus.get("counts")
    descriptions = corpus.get("descriptions")
    if not isinstance(generated, str) or not generated.strip():
        raise CorpusValidationError("corpus.generated must be a non-empty timestamp")
    try:
        datetime.fromisoformat(generated.replace("Z", "+00:00"))
    except ValueError as exc:
        raise CorpusValidationError("corpus.generated must be an ISO-8601 timestamp") from exc

    if not isinstance(counts, dict) or set(counts) != set(MANAGER_PREFIXES):
        raise CorpusValidationError(
            f"corpus.counts must contain exactly: {', '.join(MANAGER_PREFIXES)}"
        )
    for manager, count in counts.items():
        if isinstance(count, bool) or not isinstance(count, int) or count < 0:
            raise CorpusValidationError(f"count for {manager!r} must be a non-negative integer")
    if not isinstance(descriptions, dict):
        raise CorpusValidationError("corpus.descriptions must be a JSON object")

    actual_counts = description_counts(descriptions)
    if counts != actual_counts:
        raise CorpusValidationError(
            f"declared counts {counts!r} do not match description keys {actual_counts!r}"
        )
    if sum(counts.values()) != len(descriptions):
        raise CorpusValidationError("manager counts do not add up to the description total")

    if not enforce_production_floors:
        return

    for manager in MANAGER_PREFIXES:
        minimum = PRODUCTION_MIN_COUNTS[manager]
        if last_good_counts is not None:
            previous = last_good_counts.get(manager)
            if isinstance(previous, int) and not isinstance(previous, bool):
                minimum = max(minimum, math.ceil(previous * LAST_GOOD_RETENTION))
        if counts[manager] < minimum:
            raise CorpusValidationError(
                f"{manager} produced {counts[manager]} descriptions; "
                f"a production write requires at least {minimum}"
            )


def load_corpus(path: Path) -> dict[str, object]:
    """Load and structurally validate an existing last-good corpus."""
    try:
        with open(path, encoding="utf-8") as file:
            corpus = json.load(file)
    except (OSError, json.JSONDecodeError) as exc:
        raise CorpusValidationError(f"could not read last-good corpus at {path}: {exc}") from exc
    validate_corpus(corpus)
    return corpus


def write_corpus_atomic(corpus: dict[str, object], output: Path) -> None:
    """Write compact JSON beside the destination, then atomically replace it."""
    validate_corpus(corpus)
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=output.parent,
            prefix=f".{output.name}.",
            suffix=".tmp",
            delete=False,
        ) as temporary:
            temporary_path = Path(temporary.name)
            json.dump(corpus, temporary, ensure_ascii=False, separators=(",", ":"))
            temporary.flush()
            os.fsync(temporary.fileno())
        os.replace(temporary_path, output)
        temporary_path = None
    finally:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)


def clean_existing(output: Path) -> int:
    """Re-clean a corpus on disk. Touches no network and keeps its date."""
    try:
        with open(output, encoding="utf-8") as file:
            corpus = json.load(file)
        before = corpus["descriptions"]
        cleaned = clean_descriptions(before, add_curated=True)
        write_corpus_atomic(build_corpus(cleaned, generated=corpus["generated"]), output)
    except (OSError, KeyError, TypeError, json.JSONDecodeError, CorpusValidationError) as exc:
        print(f"ERROR: could not clean {output}: {exc}", file=sys.stderr)
        return 1
    dropped = sum(1 for key in before if key not in cleaned)
    added = sum(1 for key in cleaned if key not in before)
    changed = sum(1 for key in cleaned if key in before and cleaned[key] != before[key])
    print(f"✓ {len(cleaned)} descriptions: {changed} cleaned, {dropped} dropped, {added} added")
    return 0


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def _argument_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Generate Installory package descriptions corpus."
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=None,
        metavar="N",
        help="Cap pip and npm to N packages each (useful for fast partial runs).",
    )
    parser.add_argument("--no-pip", action="store_true", help="Skip PyPI.")
    parser.add_argument("--no-npm", action="store_true", help="Skip npm.")
    parser.add_argument(
        "--output",
        type=Path,
        default=None,
        metavar="PATH",
        help=(
            "Write to PATH instead of the production corpus. Partial runs are safe "
            "when directed to a separate output."
        ),
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help=(
            "Fetch and validate without replacing an output corpus. "
            "Ignored caches and missing seed files may still be updated."
        ),
    )
    parser.add_argument(
        "--clean-existing",
        action="store_true",
        help=(
            "Re-apply the cleaning rules to the existing output corpus without "
            "fetching anything. Its generation date is kept."
        ),
    )
    parser.add_argument(
        "--allow-partial",
        action="store_true",
        help=(
            "Explicitly allow --limit/--no-* output to replace the production corpus. "
            "This bypasses production count floors and is intentionally unsafe."
        ),
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _argument_parser()
    args = parser.parse_args(argv)

    if args.limit is not None and args.limit <= 0:
        parser.error("--limit must be greater than zero")

    partial = args.limit is not None or args.no_pip or args.no_npm
    output = (args.output or OUTPUT).expanduser().resolve()
    production_output = output == OUTPUT.resolve()

    if args.allow_partial and not partial:
        parser.error("--allow-partial is only valid with --limit or --no-*")
    if partial and production_output and not args.check and not args.allow_partial:
        parser.error(
            "partial runs cannot overwrite App/Resources/descriptions.json by default; "
            "use --output PATH, --check, or explicitly pass --allow-partial"
        )

    if args.clean_existing:
        if partial or args.check:
            parser.error("--clean-existing cannot be combined with other modes")
        return clean_existing(output)

    descriptions: dict[str, str] = {}

    # Homebrew is always fetched — it's bulk and fast.
    descriptions.update(fetch_homebrew())

    if not args.no_pip:
        descriptions.update(fetch_pypi(args.limit))

    if not args.no_npm:
        descriptions.update(fetch_npm(args.limit))

    descriptions = clean_descriptions(descriptions, add_curated=not partial)

    try:
        corpus = build_corpus(descriptions)
        last_good_counts: dict[str, int] | None = None
        enforce_production_floors = production_output and not partial
        if enforce_production_floors and output.exists():
            last_good = load_corpus(output)
            stored_counts = last_good["counts"]
            assert isinstance(stored_counts, dict)
            last_good_counts = {
                manager: stored_counts[manager] for manager in MANAGER_PREFIXES
            }
        validate_corpus(
            corpus,
            enforce_production_floors=enforce_production_floors,
            last_good_counts=last_good_counts,
        )
    except CorpusValidationError as exc:
        print(f"\nERROR: refusing to replace the corpus: {exc}", file=sys.stderr)
        return 1

    counts = corpus["counts"]
    assert isinstance(counts, dict)
    total = sum(counts.values())
    if args.check:
        print(f"\n✓ {total} descriptions validated; output corpus unchanged")
    else:
        write_corpus_atomic(corpus, output)
        try:
            display_output = output.relative_to(REPO_ROOT)
        except ValueError:
            display_output = output
        print(f"\n✓ {total} descriptions written atomically to {display_output}")
    print(
        f"  brew={counts['brew']}, cask={counts['brewCask']}, "
        f"pip={counts['pip']}, npm={counts['npm']}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
