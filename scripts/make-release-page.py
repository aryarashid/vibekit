#!/usr/bin/env python3
"""Writes the body of a GitHub release page.

GitHub's generated notes are only a list of pull requests. Someone who lands on a release
from a search result or a shared link should first learn what Vibe Kit is and how to get it,
so this puts a short intro and the download link above those notes.

The Sparkle update window keeps the plain generated notes (scripts/release.sh reads
RELEASE_NOTES_FILE). This file is only for the release page.

  scripts/make-release-page.py --version 1.4.9 --repo aryarashid/vibekit \
      --notes build/release-notes.md --output build/release-page.md
"""
import argparse
import re
import sys

TAGLINE = "Find and manage your local dev servers from the macOS menu bar."
SUMMARY = (
    "Vibe Kit shows every dev server on your Mac with its project, branch and status, "
    "and lets you save local servers and workers as a workspace. Start, stop or restart the group together. "
    "It also keeps your coding-agent prompts, and has a `vibekit` command line and an MCP server."
)


def build(version: str, repo: str, notes: str) -> str:
    tag = f"v{version}"
    base = f"https://github.com/{repo}"
    lines = [
        f"**{TAGLINE}**",
        "",
        SUMMARY,
        "",
        f"**[Download Vibe Kit {version} for macOS (.dmg)]({base}/releases/download/{tag}/Vibe-Kit.dmg)**",
        "",
        "Requires macOS 14 or later. Signed and notarized, for Apple silicon and Intel. "
        "Free and open source (MIT). Installed copies update themselves.",
        "",
        "Or install with Homebrew: `brew install --cask rubix-labs-hq/tap/vibekit`",
        "",
        f"[Install guide]({base}#install-and-try-it) · [All features]({base}#what-it-does) · "
        f"[Command line & MCP]({base}#command-line--mcp) · [Troubleshooting]({base}#troubleshooting)",
    ]
    notes = notes.strip()
    if notes:
        # Generated notes start with "## What's Changed"; keep their own heading when present.
        if not re.match(r"^#{1,6}\s", notes):
            lines += ["", "## What's changed"]
        lines += ["", notes]
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--version", required=True, help="Version without the v, like 1.4.9")
    parser.add_argument("--repo", required=True, help="owner/name on GitHub")
    parser.add_argument("--notes", help="Generated Markdown release notes")
    parser.add_argument("--output", required=True)
    args = parser.parse_args()

    if not re.fullmatch(r"\d+(\.\d+)*", args.version):
        parser.error("--version must look like 1.4.9")
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", args.repo):
        parser.error("--repo must look like owner/name")

    notes = ""
    if args.notes:
        with open(args.notes, encoding="utf-8") as f:
            notes = f.read()
    with open(args.output, "w", encoding="utf-8") as f:
        f.write(build(args.version, args.repo, notes))
    return 0


if __name__ == "__main__":
    sys.exit(main())
