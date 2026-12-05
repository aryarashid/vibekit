#!/bin/bash
# Checks what people and search engines see before they install Vibe Kit: the social preview
# card, the README's links, anchors and image alt text, and the release page body. No network.
# Run by CI.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 - "$tmp" <<'EOF'
import glob, os, plistlib, re, struct, subprocess, sys, urllib.parse

tmp = sys.argv[1]
fails = 0
def check(name, ok, detail=""):
    global fails
    print(("ok   " if ok else "FAIL ") + name + ("" if ok else f": {detail}"))
    if not ok:
        fails += 1

# The social preview card: 1280x640 (GitHub's recommended size, 2:1 for X and Open Graph),
# opaque so no site paints its transparency black, and under GitHub's 1 MB upload limit.
card = "docs/images/social-preview.png"
if os.path.exists(card):
    data = open(card, "rb").read()
    is_png = data[:8] == b"\x89PNG\r\n\x1a\n" and data[12:16] == b"IHDR"
    width, height, depth, color_type = struct.unpack(">IIBB", data[16:26]) if is_png else (0, 0, 0, 0)
    check("social preview is a PNG", is_png)
    check("social preview is 1280x640", (width, height) == (1280, 640), f"{width}x{height}")
    check("social preview has no alpha channel", color_type in (0, 2), f"PNG color type {color_type}")
    check("social preview is under 1 MB", len(data) < 1_000_000, f"{len(data)} bytes")
else:
    check("social preview exists", False, card)

# The README: relative links and images resolve, in-page anchors exist, and every image has alt text.
readme = open("README.md", encoding="utf-8").read()
prose = re.sub(r"```.*?```", "", readme, flags=re.S)

def slug(heading):
    # GitHub's anchor rule: lowercase, drop punctuation except - and _, spaces become -.
    text = re.sub(r"[`*_]", "", heading).strip().lower()
    return re.sub(r"[^\w\- ]", "", text).replace(" ", "-")

anchors = {slug(h) for h in re.findall(r"^#{1,6}\s+(.+?)\s*$", prose, flags=re.M)}

links = re.findall(r"\]\(([^)\s]+)\)", prose)
links += re.findall(r'(?:src|srcset|href)="([^"]+)"', prose)
for link in links:
    if re.match(r"^[a-z]+:", link):
        continue
    if link.startswith("#"):
        check(f"README anchor {link}", link[1:] in anchors, "no heading makes this anchor")
        continue
    path = urllib.parse.unquote(link.split("#")[0])
    check(f"README link {path}", os.path.exists(path), "file is missing")

for tag in re.findall(r"<img\b[^>]*>", prose):
    alt = re.search(r'alt="([^"]*)"', tag)
    check(f"README image has alt text: {tag[:60]}", bool(alt and alt.group(1).strip()), "empty or missing alt")
for alt, src in re.findall(r"!\[([^\]]*)\]\(([^)]+)\)", prose):
    check(f"README image has alt text: {src}", bool(alt.strip()), "empty alt")

# The first lines are what GitHub and search results quote.
first = [line for line in readme.splitlines() if line.strip()][:2]
check("README opens with the product name", first and first[0].strip() == "# Vibe Kit", first[:1])
check("README second line says what it does", len(first) > 1 and "dev servers" in first[1] and "macOS" in first[1], first[1:2])
check("README prose has no em dashes", "\u2014" not in prose, "found em dash in README prose")

# Check docs/RELEASING.md links, anchors and prose style too.
releasing = open("docs/RELEASING.md", encoding="utf-8").read()
releasing_prose = re.sub(r"```.*?```", "", releasing, flags=re.S)
releasing_anchors = {slug(h) for h in re.findall(r"^#{1,6}\s+(.+?)\s*$", releasing_prose, flags=re.M)}
for link in re.findall(r"\]\(([^)\s]+)\)", releasing_prose):
    if re.match(r"^[a-z]+:", link):
        continue
    if link.startswith("#"):
        check(f"RELEASING.md anchor {link}", link[1:] in releasing_anchors, "no heading makes this anchor")
        continue
    path = os.path.normpath(os.path.join("docs", urllib.parse.unquote(link.split("#")[0])))
    check(f"RELEASING.md link {link}", os.path.exists(path), f"{path} is missing")
check("RELEASING.md prose has no em dashes", "\u2014" not in releasing_prose, "found em dash in docs/RELEASING.md")

for view_path in sorted(glob.glob("Sources/VibeKit/Views/*.swift")):
    view_src = open(view_path, encoding="utf-8").read()
    check(f"{view_path} has no em dashes", "\u2014" not in view_src, f"found em dash in {view_path}")

# Public metadata consistency: VERSION, Resources/Info.plist, Package.swift, and README.md.
version = open("VERSION", encoding="utf-8").read().strip()
check("VERSION is semver", bool(re.fullmatch(r"\d+\.\d+\.\d+", version)), version)
with open("Resources/Info.plist", "rb") as f:
    plist = plistlib.load(f)
min_os = str(plist.get("LSMinimumSystemVersion", ""))
min_os_major = min_os.split(".", 1)[0]
check("Info.plist LSMinimumSystemVersion is valid", min_os_major.isdigit(), min_os)
pkg_src = open("Package.swift", encoding="utf-8").read()
check(f"Package.swift matches Info.plist macOS {min_os_major}",
      f".macOS(.v{min_os_major})" in pkg_src, f"expected .macOS(.v{min_os_major}) in Package.swift")
check(f"README documents macOS {min_os_major} requirement",
      f"macOS {min_os_major} or later" in readme, f"missing 'macOS {min_os_major} or later' in README.md")
service_items = [item.get("NSMenuItem", {}).get("default", "") for item in plist.get("NSServices", [])]
check("Info.plist defines Services menu item", bool(service_items and all(service_items)), str(service_items))
for item in service_items:
    check(f"README documents Services item '{item}'", item in readme, f"'{item}' missing from README.md")

# Keep CLI commands, MCP tools/arguments and prompt variables in sync with the source code.
cli_src = open("Sources/VibeKit/CLIArguments.swift", encoding="utf-8").read()
usage_match = re.search(r'static let usage = """(.*?)"""', cli_src, flags=re.S)
check("CLIArguments.usage found", bool(usage_match), "could not parse CLIArguments.usage")
if usage_match:
    usage = usage_match.group(1)
    cli_tokens = sorted(set(re.findall(r"(?:--[a-z][a-z-]*|(?<![A-Za-z0-9-])-[a-z]\b|\b(?:port|stop|restart|logs|prompt)\b)", usage)))
    for token in cli_tokens:
        found = bool(re.search(r"(?<![A-Za-z0-9_-])" + re.escape(token) + r"(?![A-Za-z0-9_-])", readme))
        check(f"README documents CLI token {token}", found, f"{token} missing from README.md")

mcp_src = open("Sources/VibeKit/MCPServer.swift", encoding="utf-8").read()
tool_block = re.search(r"private enum Tool:.*?var control:", mcp_src, flags=re.S)
check("MCPServer Tool enum found", bool(tool_block), "could not parse MCPServer Tool enum")
if tool_block:
    mcp_tools = re.findall(r'=\s*"([a-z_]+)"', tool_block.group(0))
    check("MCPServer defines tools", len(mcp_tools) >= 7, f"found {mcp_tools}")
    for tool in mcp_tools:
        check(f"README documents MCP tool {tool}", f"`{tool}`" in readme, f"`{tool}` missing from README.md")

field_block = re.search(r"enum Field: String \{(.*?)var type:", mcp_src, flags=re.S)
check("MCPServer Field enum found", bool(field_block), "could not parse MCPServer Field enum")
if field_block:
    mcp_fields = []
    for line in field_block.group(1).splitlines():
        line = line.strip()
        if not line.startswith("case "):
            continue
        for item in line[len("case "):].split(","):
            item = item.strip()
            if not item:
                continue
            if "=" in item:
                mcp_fields.append(item.split("=", 1)[1].strip().strip('"'))
            else:
                mcp_fields.append(item)
    check("MCPServer defines tool parameters", len(mcp_fields) >= 8, f"found {mcp_fields}")
    for field in mcp_fields:
        check(f"README documents MCP parameter {field}", f"`{field}`" in readme, f"`{field}` missing from README.md")

prompts_src = open("Sources/VibeKitCore/Prompts.swift", encoding="utf-8").read()
vars_match = re.search(r"public static let supported: \[String\] = \[([^\]]+)\]", prompts_src)
check("PromptVariables.supported found", bool(vars_match), "could not parse PromptVariables.supported")
if vars_match:
    prompt_vars = re.findall(r'"([a-z]+)"', vars_match.group(1))
    for var in prompt_vars:
        token = "{{" + var + "}}"
        check(f"README documents prompt variable {token}", token in readme, f"{token} missing from README.md")

# Keep Docker socket paths, Settings shortcuts/toggles, and CLI stale-link Repair docs in sync with source code.
container_src = open("Sources/VibeKitCore/ContainerResolver.swift", encoding="utf-8").read()
socket_block = re.search(r"public static func socketPaths\(.*?\n    \}", container_src, flags=re.S)
check("ContainerResolver.socketPaths found", bool(socket_block), "could not parse ContainerResolver.socketPaths")
if socket_block:
    body_text = socket_block.group(0)
    expected_sockets = ["DOCKER_HOST"]
    for prefix, path in re.findall(r'(home \+ )?"(/[^"]+\.sock)"', body_text):
        expected_sockets.append(("~" if prefix else "") + path)
    check("ContainerResolver.socketPaths lists sockets", len(expected_sockets) >= 4, str(expected_sockets))
    for sock in expected_sockets:
        check(f"README documents container socket {sock}", f"`{sock}`" in readme, f"`{sock}` missing from README.md")

settings_src = open("Sources/VibeKit/Views/SettingsPage.swift", encoding="utf-8").read()
keyboard_section = re.search(r"## Keyboard\n(.*?)(?:\n## |\Z)", readme, flags=re.S)
check("README Keyboard section found", bool(keyboard_section), "missing ## Keyboard section")
if keyboard_section:
    kb_text = keyboard_section.group(1)
    shortcut_keys = re.findall(r'shortcut\("([^"]+)",', settings_src)
    check("SettingsPage defines keyboard shortcuts", len(shortcut_keys) >= 12, f"found {len(shortcut_keys)}")
    seen_caps = set()
    for raw_keys in shortcut_keys:
        for cap in raw_keys.split("  "):
            cap = cap.strip()
            if cap in seen_caps:
                continue
            seen_caps.add(cap)
            needle = "⌘1 to ⌘9" if cap == "⌘1–⌘9" else cap
            check(f"README Keyboard documents Settings shortcut {cap}", needle in kb_text, f"{needle} missing from ## Keyboard")

cli_installer_src = open("Sources/VibeKit/CLIInstaller.swift", encoding="utf-8").read()
check("CLIInstaller supports stale symlink repair", "case " in cli_installer_src and "stale(" in cli_installer_src)
check("SettingsPage exposes Repair button for stale CLI link", 'Button("Repair")' in settings_src)
check("README documents Settings Repair for stale vibekit link",
      "**Repair**" in readme and "Settings › Command line" in readme, "missing Repair docs in README.md")
for setting_label in [
    "Launch at login",
    "Show other listeners (apps and system services)",
    "Open Servers from anywhere",
    "Open Prompts from anywhere",
    "Stay awake after closing the lid",
    "Paste into the front app when picking a prompt",
    "Restore clipboard after pasting",
]:
    check(f"SettingsPage defines toggle '{setting_label}'", f'toggle("{setting_label}"' in settings_src)
    check(f"README documents toggle '{setting_label}'", f"**{setting_label}**" in readme)

# The release page: what Vibe Kit is, a download link for that exact version, then the generated notes.
notes = os.path.join(tmp, "notes.md")
page = os.path.join(tmp, "page.md")
open(notes, "w").write("## What's Changed\n* Faster scans by @someone in https://github.com/o/r/pull/9\n")
subprocess.run(["python3", "scripts/make-release-page.py", "--version", "9.8.7", "--repo", "aryarashid/vibekit",
                "--notes", notes, "--output", page], check=True)
body = open(page).read()
check("release page starts with the tagline", body.startswith("**Find and manage your local dev servers from the macOS menu bar.**"), body[:80])
check("release page links this version's DMG",
      "https://github.com/aryarashid/vibekit/releases/download/v9.8.7/Vibe-Kit.dmg" in body, body)
check(f"release page says what it needs (macOS {min_os_major})", f"macOS {min_os_major} or later" in body, body)
check("release page links Troubleshooting", "github.com/aryarashid/vibekit#troubleshooting" in body, body)
check("release page has no em dashes", "\u2014" not in body, "found em dash in release page")
check("release page keeps the generated notes after the intro",
      body.index("Download Vibe Kit") < body.index("## What's Changed") and "Faster scans" in body, body)
for anchor in re.findall(r"github\.com/aryarashid/vibekit#([\w-]+)", body):
    check(f"release page anchor #{anchor} is in the README", anchor in anchors, "no heading makes this anchor")

open(notes, "w").write("* A bare list with no heading\n")
subprocess.run(["python3", "scripts/make-release-page.py", "--version", "1.0", "--repo", "a/b",
                "--notes", notes, "--output", page], check=True)
check("release page adds a heading to bare notes", "## What's changed\n\n* A bare list" in open(page).read())

bad = subprocess.run(["python3", "scripts/make-release-page.py", "--version", "1.0; rm", "--repo", "a/b", "--output", page],
                     capture_output=True)
check("release page rejects a malformed version", bad.returncode != 0)

# The workflow puts the page body on GitHub, and keeps the plain notes for the in-app update window.
workflow = open(".github/workflows/release.yml").read()
check("release workflow publishes the release page body", "--notes-file build/release-page.md" in workflow)
check("update window still gets the plain notes", "RELEASE_NOTES_FILE: build/release-notes.md" in workflow)

if fails:
    print(f"{fails} failed")
    sys.exit(1)
print("All public metadata checks passed")
EOF
