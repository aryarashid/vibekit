#!/bin/bash
# Checks what people and search engines see before they install Vibe Kit: the social preview
# card, the README's links, anchors and image alt text, and the release page body. No network.
# Run by CI.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 - "$tmp" <<'EOF'
import glob, json, os, plistlib, re, struct, subprocess, sys, urllib.parse, xml.etree.ElementTree as ET
from html.parser import HTMLParser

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
    if os.path.exists(path) and path.endswith(".png"):
        img_data = open(path, "rb").read()
        valid_png = img_data[:8] == b"\x89PNG\r\n\x1a\n" and img_data[12:16] == b"IHDR"
        img_w, img_h = struct.unpack(">II", img_data[16:24]) if valid_png else (0, 0)
        check(f"README image {path} is a valid PNG", valid_png and img_w > 0 and img_h > 0, f"{img_w}x{img_h}")
        check(f"README image {path} is under 5 MB", len(img_data) < 5_000_000, f"{len(img_data)} bytes")

for tag in re.findall(r"<img\b[^>]*>", prose):
    alt = re.search(r'alt="([^"]*)"', tag)
    check(f"README image has alt text: {tag[:60]}", bool(alt and alt.group(1).strip()), "empty or missing alt")
for alt, src in re.findall(r"!\[([^\]]*)\]\(([^)]+)\)", prose):
    check(f"README image has alt text: {src}", bool(alt.strip()), "empty alt")

# The Homebrew cask lives in the Rubix Labs tap; every install surface should offer the same command.
BREW_INSTALL = "brew install --cask rubix-labs-hq/tap/vibekit"
check("README offers the Homebrew cask", BREW_INSTALL in readme)

# The first lines are what GitHub and search results quote.
first = [line for line in readme.splitlines() if line.strip()][:2]
check("README opens with the product name", first and first[0].strip() == "# Vibe Kit", first[:1])
check("README second line says what it does", len(first) > 1 and "dev servers" in first[1] and "macOS" in first[1], first[1:2])
check("README prose has no em dashes", "\u2014" not in prose, "found em dash in README prose")

# Heading hierarchy: one H1 and no skipped heading levels (for example H2 straight to H4).
# Parses both ATX headings (up to 3 leading spaces) and Setext H1/H2 underlines.
headings = []
prose_lines = prose.splitlines()
for idx, line in enumerate(prose_lines):
    atx = re.match(r"^\s{0,3}(#{1,6})\s+(.+?)\s*#*\s*$", line)
    if atx:
        headings.append((len(atx.group(1)), atx.group(2).strip()))
    elif idx > 0 and re.match(r"^\s{0,3}(=+|-+)\s*$", line) and prose_lines[idx - 1].strip():
        # Skip horizontal rules or table separator lines; Setext underlines sit immediately under plain heading text.
        prev = prose_lines[idx - 1].strip()
        if not prev.startswith(("|", "-", "*", ">", "#")):
            headings.append((1 if line.lstrip().startswith("=") else 2, prev))
h1s = [text for level, text in headings if level == 1]
check("README has a single H1 heading", len(h1s) == 1, f"found {h1s}")
skipped_headings = [
    f"H{prev_lvl} '{prev_text}' -> H{lvl} '{text}'"
    for (prev_lvl, prev_text), (lvl, text) in zip(headings, headings[1:])
    if lvl > prev_lvl + 1
]
check("README heading hierarchy does not skip levels", not skipped_headings, ", ".join(skipped_headings))

for copy_path in sorted(glob.glob("Sources/VibeKit/Views/*.swift")) + [
    "Sources/VibeKit/CLIArguments.swift",
    "Sources/VibeKit/MCPServer.swift",
    "Sources/VibeKit/Settings.swift",
    "Sources/VibeKit/Updater.swift",
]:
    copy_src = open(copy_path, encoding="utf-8").read()
    check(f"{copy_path} has no em dashes", "\u2014" not in copy_src, f"found em dash in {copy_path}")

# Public metadata consistency: VERSION, Resources/Info.plist, Package.swift, and README.md.
version = open("VERSION", encoding="utf-8").read().strip()
check("VERSION is semver", bool(re.fullmatch(r"\d+\.\d+\.\d+", version)), version)
with open("Resources/Info.plist", "rb") as f:
    plist = plistlib.load(f)
min_os = str(plist.get("LSMinimumSystemVersion", ""))
min_os_major = min_os.split(".", 1)[0]
check("Info.plist LSMinimumSystemVersion is valid", min_os_major.isdigit(), min_os)
check("Info.plist LSApplicationCategoryType is developer-tools",
      plist.get("LSApplicationCategoryType") == "public.app-category.developer-tools",
      str(plist.get("LSApplicationCategoryType")))
check("Info.plist NSHumanReadableCopyright matches MIT license",
      "MIT" in str(plist.get("NSHumanReadableCopyright", "")) and "MIT" in readme,
      str(plist.get("NSHumanReadableCopyright")))
check("Info.plist CFBundleDisplayName is Vibe Kit",
      plist.get("CFBundleDisplayName") == "Vibe Kit", str(plist.get("CFBundleDisplayName")))
check("Info.plist disables Sparkle system profile (matches Privacy docs)",
      plist.get("SUEnableSystemProfile") is False and "send no system profile" in readme,
      str(plist.get("SUEnableSystemProfile")))
check("Info.plist checks for updates daily (86400s, matches Updates docs)",
      plist.get("SUScheduledCheckInterval") == 86400 and "once a day" in readme,
      str(plist.get("SUScheduledCheckInterval")))
pkg_src = open("Package.swift", encoding="utf-8").read()
check(f"Package.swift matches Info.plist macOS {min_os_major}",
      f".macOS(.v{min_os_major})" in pkg_src, f"expected .macOS(.v{min_os_major}) in Package.swift")
check(f"README documents macOS {min_os_major} requirement",
      f"macOS {min_os_major} or later" in readme, f"missing 'macOS {min_os_major} or later' in README.md")
appcast_src = open("scripts/make-appcast.py", encoding="utf-8").read()
check(f"make-appcast.py default --min-os matches Info.plist ({min_os})",
      f'default="{min_os}"' in appcast_src, f'expected default="{min_os}" in scripts/make-appcast.py')
check("make-appcast.py default --title matches Info.plist display name",
      f'default="{plist.get("CFBundleDisplayName")}"' in appcast_src, "title mismatch in scripts/make-appcast.py")
check("make-appcast.py default --link points to repo",
      'default="https://github.com/aryarashid/vibekit"' in appcast_src, "link mismatch in scripts/make-appcast.py")
release_page_src = open("scripts/make-release-page.py", encoding="utf-8").read()
tagline_match = re.search(r'TAGLINE\s*=\s*"([^"]+)"', release_page_src)
check("make-release-page.py defines TAGLINE", bool(tagline_match), "could not parse TAGLINE")
if tagline_match:
    tagline = tagline_match.group(1)
    check("make-appcast.py RSS channel description matches make-release-page.py TAGLINE",
          f'default="{tagline}"' in appcast_src and "<description>{escape(args.description)}</description>" in appcast_src,
          "RSS channel description mismatch in scripts/make-appcast.py")
readme_art_src = open("scripts/make-readme-art.swift", encoding="utf-8").read()
check(f"make-readme-art.swift social card matches Info.plist (macOS {min_os_major}+)",
      f"macOS {min_os_major}+" in readme_art_src, f"expected 'macOS {min_os_major}+' in scripts/make-readme-art.swift")
release_sh_src = open("scripts/release.sh", encoding="utf-8").read()
dmg_match = re.search(r'DMG="build/([^"]+)"', release_sh_src)
check("release.sh defines DMG filename", bool(dmg_match), "could not parse DMG= in scripts/release.sh")
if dmg_match:
    dmg_name = dmg_match.group(1)
    check(f"README latest download link uses {dmg_name}",
          f"https://github.com/aryarashid/vibekit/releases/latest/download/{dmg_name}" in readme,
          f"missing latest download URL for {dmg_name} in README.md")
    check(f"make-release-page.py download link uses {dmg_name}",
          f"/releases/download/{{tag}}/{dmg_name}" in release_page_src,
          f"missing {dmg_name} download URL in scripts/make-release-page.py")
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
check("CLIInstaller guards uninstalled release bundles and provides PATH setup helpers",
      "static func canInstall(" in cli_installer_src
      and "static func isDirectoryInPath(" in cli_installer_src
      and "static func pathSetupCommand(" in cli_installer_src)
check("SettingsPage exposes Repair button for stale CLI link", 'Button("Repair")' in settings_src)
check("SettingsPage guards CLI install for uninstalled bundles and warns when CLI dir is off PATH",
      "CLIInstaller.canInstall()" in settings_src
      and "CLIInstaller.isDirectoryInPath(" in settings_src
      and "CLIInstaller.pathSetupCommand(" in settings_src)
check("README documents Settings Repair for stale vibekit link",
      "**Repair**" in readme and "Settings › Command line" in readme, "missing Repair docs in README.md")
lid_engine_src = open("Sources/VibeKitLidCore/LidSleepEngine.swift", encoding="utf-8").read()
low_batt_match = re.search(r"public static let lowBatteryPercent\s*=\s*(\d+)", lid_engine_src)
check("LidSleepEngine.lowBatteryPercent found", bool(low_batt_match), "could not parse lowBatteryPercent")
if low_batt_match:
    pct = f"{low_batt_match.group(1)}%"
    check(f"README documents LidSleepEngine low-battery threshold ({pct})", pct in readme, f"missing {pct} in README.md")
    check(f"SettingsPage lid-sleep low-battery notice matches LidSleepEngine ({pct}, lid-open and docked)",
          pct in settings_src and "stops holding the Mac awake" in settings_src
          and "While not docked" in settings_src and "(open or closed)" not in settings_src,
          "SettingsPage low-battery text should match LidSleepEngine lid-open and docked behavior")
setting_toggles = re.findall(r'toggle\("([^"]+)"', settings_src)
check("SettingsPage defines toggles", len(setting_toggles) >= 10, f"found {setting_toggles}")
for setting_label in setting_toggles:
    check(f"README documents toggle '{setting_label}'", f"**{setting_label}**" in readme,
          f"'**{setting_label}**' missing from README.md")

# Accessibility & contrast view wiring guards (SwiftUI omits AccessibilityNodes when no AX client is attached in tests).
prompt_views_src = open("Sources/VibeKit/Views/PromptViews.swift", encoding="utf-8").read()
components_src = open("Sources/VibeKit/Views/Components.swift", encoding="utf-8").read()
panel_root_src = open("Sources/VibeKit/Views/PanelRootView.swift", encoding="utf-8").read()
check("PromptRow exposes .isButton trait", ".accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)" in prompt_views_src)
check("PromptRow exposes paste/copy accessibility hint", ".accessibilityHint(Self.accessibilityHint(willPaste: willPaste))" in prompt_views_src)
check("PromptRow Copied badge uses Theme.violetChip",
      ".foregroundStyle(Theme.violetChip)" in prompt_views_src and "Theme.Chip.promptCopiedBadgeFill" in prompt_views_src)
check("BrandMark exposes overall status label to VoiceOver",
      ".accessibilityElement(children: .ignore)" in components_src and ".accessibilityLabel(help ?? \"\")" in components_src)
check("ServerListPage and PromptListPage pass overallLightHelp to BrandMark",
      "BrandMark(state: store.overallLight, help: store.overallLightHelp)" in panel_root_src
      and "BrandMark(state: store.overallLight, help: store.overallLightHelp)" in prompt_views_src)
check("Stop All confirm button uses Theme.dangerChip",
      "ink: confirmStopAll ? Theme.dangerChip : Theme.readout" in panel_root_src)
theme_src = open("Sources/VibeKit/Views/Theme.swift", encoding="utf-8").read()
server_row_src = open("Sources/VibeKit/Views/ServerRow.swift", encoding="utf-8").read()
prompt_store_src = open("Sources/VibeKit/PromptStore.swift", encoding="utf-8").read()
check("Theme supports macOS Increase Contrast appearances",
      ".accessibilityHighContrastDarkAqua" in theme_src and ".accessibilityHighContrastAqua" in theme_src)
check("ServerRow wires accessibilityHint",
      ".accessibilityHint(Self.accessibilityHint(for: server, isExpanded: isExpanded))" in server_row_src)
check("PromptStore extends Undo window under VoiceOver",
      "static func undoDeleteWindow(voiceOver: Bool)" in prompt_store_src)
check("ServerListPage and PromptListPage guard withAnimation with reduceMotion",
      "withAnimation(reduceMotion ? nil :" in panel_root_src and "withAnimation(reduceMotion ? nil :" in prompt_views_src)
unguarded_animations = []
for view_path in sorted(glob.glob("Sources/VibeKit/Views/*.swift")):
    for lineno, line in enumerate(open(view_path, encoding="utf-8"), 1):
        stripped = line.strip()
        if stripped.startswith("//"):
            continue
        if re.search(r"\bwithAnimation\s*[({]|\.\s*animation\(", stripped):
            if "reduceMotion ? nil :" not in stripped and ".animation(nil" not in stripped:
                unguarded_animations.append(f"{view_path}:{lineno}")
check("Every SwiftUI animation in Views guards against reduceMotion",
      not unguarded_animations, ", ".join(unguarded_animations))
check("LidSleepIndicator exposes outdated helper state and Opens Settings hint to VoiceOver",
      "static func accessibilityLabel(paused: Bool, minutes: Int, outdated: Bool)" in components_src
      and ".accessibilityLabel(Self.accessibilityLabel(paused: paused, minutes: settings.lidSleepMinutes," in components_src
      and components_src.count('.accessibilityHint("Opens Settings")') >= 2)
recent_row_src = open("Sources/VibeKit/Views/RecentRow.swift", encoding="utf-8").read()
log_page_src = open("Sources/VibeKit/Views/LogPage.swift", encoding="utf-8").read()
server_detail_src = open("Sources/VibeKit/Views/ServerDetail.swift", encoding="utf-8").read()
panel_switch_block = re.search(r"struct PanelSwitch: ToggleStyle \{.*?\n\}", components_src, flags=re.S)
key_cap_block = re.search(r"struct KeyCap: View \{.*?\n\}", components_src, flags=re.S)
check("PanelSwitch adapts track and border boundaries to Increase Contrast",
      bool(panel_switch_block)
      and "@Environment(\\.colorSchemeContrast)" in panel_switch_block.group(0)
      and "Self.trackOpacity(" in panel_switch_block.group(0)
      and "Self.borderOpacity(" in panel_switch_block.group(0)
      and "Self.borderWidth(" in panel_switch_block.group(0))
check("KeyCap adapts text and border boundaries to Increase Contrast",
      bool(key_cap_block)
      and "@Environment(\\.colorSchemeContrast)" in key_cap_block.group(0)
      and "contrast == .increased" in key_cap_block.group(0))
check("ServerRow, RecentRow, and PromptRow draw Increase Contrast selection borders",
      "contrast == .increased && (isSelected || isExpanded)" in server_row_src
      and "contrast == .increased && isSelected" in recent_row_src
      and "contrast == .increased && (isSelected || wasUsed)" in prompt_views_src)
check("PromptEditor uses Theme.readout placeholder overlay instead of dimmed native placeholder",
      'TextField("Title (optional)", text: $title, prompt: Text(""))' in prompt_views_src
      and 'Text("Title (optional)")' in prompt_views_src)
check("PromptListPage announces pin and unpin to VoiceOver for both clicks and Cmd+P",
      "static func pinAnnouncement(for prompt: Prompt, pinned: Bool)" in prompt_views_src
      and "Self.pinAnnouncement(for: prompt, pinned: pinned)" in prompt_views_src
      and "togglePin(selected)" in prompt_views_src)
check("SettingsPage and LogPage strengthen card borders under Increase Contrast",
      "contrast == .increased" in settings_src and "contrast == .increased" in log_page_src)
check("StatusChip wires separate accessibility label and re-check hint",
      ".accessibilityLabel(Self.accessibilityLabel(status: status))" in server_detail_src
      and ".accessibilityHint(Self.recheckHint)" in server_detail_src)
panel_search_block = re.search(r"struct PanelSearchField: View \{.*?\n\}", components_src, flags=re.S)
check("PanelSearchField draws Increase Contrast input outline",
      bool(panel_search_block)
      and "@Environment(\\.colorSchemeContrast)" in panel_search_block.group(0)
      and "Self.borderOpacity(" in panel_search_block.group(0)
      and "Self.borderWidth(" in panel_search_block.group(0))
check("PromptRow usage gauge adapts track and fill opacity to Increase Contrast",
      "static func gaugeTrackOpacity(highContrast: Bool)" in prompt_views_src
      and "static func gaugeFillOpacity(heat: Double, highContrast: Bool)" in prompt_views_src
      and "Self.gaugeTrackOpacity(highContrast: highContrast)" in prompt_views_src
      and "Self.gaugeFillOpacity(heat: heat, highContrast: highContrast)" in prompt_views_src)
check("ServerRow uses plain-English VoiceOver helpers for worktree and shared-port state",
      "static func worktreeAccessibilityText(" in server_row_src
      and "static func sharedPortAccessibilityText(" in server_row_src
      and "Self.worktreeAccessibilityText(" in server_row_src
      and "Self.sharedPortAccessibilityText(" in server_row_src)
check("ServerDetail labels URL, Network URL, Folder, Command, and Container rows for VoiceOver",
      "static func detailAccessibilityLabel(prefix: String?)" in server_detail_src
      and "valueText.accessibilityLabel(label)" in server_detail_src
      and all(f'accessibilityPrefix: "{label}"' in server_detail_src
              for label in ("URL", "Network URL", "Folder", "Command", "Container")))
stop_all_block = re.search(r"private func stopAllButton\(.*?\n    \}", panel_root_src, flags=re.S)
inline_btn_block = re.search(r"private func inlineButton\(.*?\n    \}", settings_src, flags=re.S)
prompt_footer_block = re.search(r"private var footer: some View \{.*?\n    \}", prompt_views_src, flags=re.S)
check("ServerDetail includes narrow-width stacked action fallback and footer/Settings buttons prevent wrapping",
      bool(re.search(r"VStack\(alignment:\s*\.leading,\s*spacing:\s*6\)\s*\{\s*projectActions\s*\n\s*if\s+!server\.isContainerControlled", server_detail_src))
      and bool(stop_all_block) and ".lineLimit(1)" in stop_all_block.group(0) and ".fixedSize()" in stop_all_block.group(0)
      and bool(re.search(r'Text\([^\n]*"Clear"\).*?\.lineLimit\(1\).*?\.fixedSize\(\)', panel_root_src, flags=re.S))
      and bool(prompt_footer_block)
      and bool(re.search(r'Text\("Undo"\).*?\.lineLimit\(1\).*?\.fixedSize\(\)', prompt_footer_block.group(0), flags=re.S))
      and bool(re.search(r'Text\("Show"\).*?\.lineLimit\(1\).*?\.fixedSize\(\)', prompt_footer_block.group(0), flags=re.S))
      and bool(inline_btn_block) and ".lineLimit(1)" in inline_btn_block.group(0) and ".fixedSize()" in inline_btn_block.group(0))
check("make-appcast.py emits RSS 2.0 item guid and link",
      '<guid isPermaLink="false">dev.vibekit.VibeKit:' in appcast_src
      and "<link>{escape(item_link)}</link>" in appcast_src)
check("README documents Increase Contrast and Reduce Motion",
      "Increase Contrast" in readme and "Reduce Motion" in readme)
check("MCPServer restart_server and README document missing executables and missing launch command refusal",
      "missing executables" in mcp_src and "missing executables" in readme
      and "without a launch command" in mcp_src and "without a launch command" in readme)
list_cmd_src = open("Sources/VibeKit/ListCommand.swift", encoding="utf-8").read()
troubleshooting_section = re.search(r"## Troubleshooting\n(.*?)(?:\n## |\Z)", readme, flags=re.S)
check("ListCommand, MCPServer, and README stay in sync on PR #58 AirPlay Receiver shared-port targeting and URLs",
      "matches.contains(where: { $0.category != .other && byPort($0) })" in list_cmd_src
      and "let shared = Server.sharedPorts(in: everything)" in list_cmd_src
      and "AirPlay Receiver" in mcp_src and "127.0.0.1" in mcp_src
      and "AirPlay Receiver" in readme and "5000" in readme and "7000" in readme
      and bool(troubleshooting_section)
      and "AirPlay Receiver" in troubleshooting_section.group(1)
      and "403" in troubleshooting_section.group(1),
      "PR #58 AirPlay Receiver port targeting / loopback URL docs out of sync")

# Keep menu bar right-click items, login-shell env handling (PR #53), process-group stop cleanup (PR #51),
# and Applications-folder gating in sync with README.md.
app_delegate_src = open("Sources/VibeKit/AppDelegate.swift", encoding="utf-8").read()
check("AppDelegate sets initial accessibilityLabel on status bar button",
      'button.setAccessibilityLabel("Vibe Kit")' in app_delegate_src)
check("AppDelegate opens the panel on first run before marking launch-at-login",
      "settings.consumeFirstRunPanelOpen()" in app_delegate_src
      and app_delegate_src.index("settings.consumeFirstRunPanelOpen()") < app_delegate_src.index("settings.enableLaunchAtLoginOnFirstRun()"))
check("ServerListPage and PromptListPage show InstallLocationBanner when running from a temporary folder",
      "InstallLocationBanner(settings: store.settings, onClose: close)" in panel_root_src
      and "InstallLocationBanner(settings: store.settings, onClose: close)" in prompt_views_src
      and "struct InstallLocationBanner: View" in components_src)
menu_titles = [
    re.sub(r"\s*\(.*\)$", "", m.group(1)).strip()
    for m in re.finditer(r'NSMenuItem\(title:\s*"([^"]+)"', app_delegate_src)
]
check("AppDelegate defines status bar menu items", len(menu_titles) >= 6, str(menu_titles))
for item in menu_titles:
    check(f"README documents menu bar item '{item}'", item in readme, f"'{item}' missing from README.md")

process_control_src = open("Sources/VibeKitCore/ProcessControl.swift", encoding="utf-8").read()
check("ProcessControl uses login-shell end marker for background-job stdout handling",
      "__VIBEKIT_ENV_END__" in process_control_src and "timeout: TimeInterval = 6" in process_control_src)
check("README documents login shell environment, background-job stdout handling, and 6-second timeout fallback",
      "$SHELL -ilc" in readme and "background job" in readme and "6 seconds" in readme
      and "Could not find" in readme,
      "missing login shell environment or PATH troubleshooting docs in README.md")
fallback_block = re.search(r"public static func fallback\(\).*?\n    \}", process_control_src, flags=re.S)
check("ShellEnvironment.fallback found", bool(fallback_block), "could not parse ShellEnvironment.fallback")
if fallback_block:
    fallback_paths = [
        p.replace("\\(home)", "~")
        for p in re.findall(r'"((?:/|\\\(home\)/)[^"]+)"', fallback_block.group(0))
        if p not in ("/usr/bin", "/bin", "/usr/sbin", "/sbin")
    ]
    check("ShellEnvironment.fallback lists extra tool directories", len(fallback_paths) >= 8, str(fallback_paths))
    for path_entry in fallback_paths:
        check(f"README documents fallback PATH entry {path_entry}", f"`{path_entry}`" in readme,
              f"`{path_entry}` missing from README.md")
check("README documents Applications-folder requirement for updates and lid sleep",
      "Applications" in readme and "Updates are off, or lid sleep asks to move Vibe Kit to Applications" in readme,
      "missing Applications-folder troubleshooting entry in README.md")

# Keep PR #55 (node watcher preload options, shell read retries) and PR #56 (retitled server Restart safety,
# automatic stale registry and log cleanup on CLI/MCP restarts) in sync with README.md.
port_scanner_src = open("Sources/VibeKitCore/PortScanner.swift", encoding="utf-8").read()
server_store_src = open("Sources/VibeKit/ServerStore.swift", encoding="utf-8").read()
headless_src = open("Sources/VibeKit/HeadlessLaunch.swift", encoding="utf-8").read()
managed_registry_src = open("Sources/VibeKit/ManagedRegistry.swift", encoding="utf-8").read()
check("PortScanner recognizes node watchers with preload/valued options before --watch (PR #55)",
      "valuedRuntimeOptions" in port_scanner_src and "isWatchMode(" in port_scanner_src)
check("README documents node --watch preload options (PR #55)",
      "`node --watch`" in readme and "`-r`" in readme and "`--import`" in readme and "`--env-file`" in readme,
      "missing node --watch preload options docs in README.md")
check("ShellEnvironment.read retries timed-out login shell reads instead of caching fallback (PR #55)",
      "public static func read(" in process_control_src
      and "guard let loaded else { return ShellEnvironment.fallback() }" in server_store_src
      and "not kept, so the next start reads your shell again" in readme
      and "relaunch Vibe Kit so the panel reloads the environment" not in readme,
      "README or ServerStore out of sync with PR #55 shell read retry behavior")
check("PortScanner treats retitled processes without a runner as non-replayable (PR #56)",
      "var argvIntact: Bool" in port_scanner_src
      and "facts.argv.dropFirst().allSatisfy(\\.isEmpty)" in port_scanner_src
      and "(facts.executable as NSString).lastPathComponent" in port_scanner_src)
check("README documents retitled servers and No launch command behavior (PR #56)",
      'process.title = "api"' in readme and "No launch command" in readme,
      "missing PR #56 retitled server Restart docs in README.md")
check("HeadlessLaunch.restart drops expired headless entries and prunes old logs (PR #56)",
      "ManagedRegistry.isCurrent" in headless_src and "pruneLogs(" in headless_src
      and "static func isCurrent(" in managed_registry_src)
check("README documents automatic expired registry and log pruning on CLI/MCP restarts (PR #56)",
      "`managed.json`" in readme and "at most the newest 50 logs under 30 days old" in readme
      and "`recents.json`" in readme,
      "missing PR #56 CLI/MCP restart cleanup docs in README.md")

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
check("release page offers the Homebrew cask", BREW_INSTALL in body, body)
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

# Static GitHub Pages site: build output, SEO/OG/JSON-LD, VERSION parity, links, onboarding, and WCAG contrast.
site_out = os.path.join(tmp, "site")
build_site = subprocess.run(["./scripts/build-site.sh", site_out], capture_output=True, text=True)
check("build-site.sh succeeds", build_site.returncode == 0, build_site.stderr.strip())
site_origin = "https://aryarashid.github.io/vibekit/"
check("README links to the public landing site", site_origin in readme, f"missing {site_origin} in README.md")

if build_site.returncode == 0:
    site_index = open(os.path.join(site_out, "index.html"), encoding="utf-8").read()
    site_404 = open(os.path.join(site_out, "404.html"), encoding="utf-8").read()
    site_privacy = open(os.path.join(site_out, "privacy.html"), encoding="utf-8").read()
    site_terms = open(os.path.join(site_out, "terms.html"), encoding="utf-8").read()
    site_css = open(os.path.join(site_out, "styles.css"), encoding="utf-8").read()
    site_robots = open(os.path.join(site_out, "robots.txt"), encoding="utf-8").read()
    site_sitemap = open(os.path.join(site_out, "sitemap.xml"), encoding="utf-8").read()
    site_manifest_raw = open(os.path.join(site_out, "site.webmanifest"), encoding="utf-8").read()
    site_llms = open(os.path.join(site_out, "llms.txt"), encoding="utf-8").read()

    for name, text in (("site/index.html", site_index), ("site/404.html", site_404), ("site/privacy.html", site_privacy), ("site/terms.html", site_terms), ("site/llms.txt", site_llms)):
        check(f"{name} has no em dashes", "\u2014" not in text, f"found em dash in {name}")

    class SiteHTMLParser(HTMLParser):
        def __init__(self):
            super().__init__()
            self.headings = []
            self.cur_h = None
            self.ids = set()
            self.dup_ids = []
            self.hrefs = []
            self.srcs = []
            self.imgs = []
            self.metas = []
            self.links = []
            self.pres = []
            self.mains = []
            self.prohibited_aria = []
            self.labeled_lists = []
            self.copy_buttons = []
            self.faq_questions = []
            self.in_faq_q = False
            self.cur_faq_q = ""
            self.title = ""
            self.in_title = False

        def handle_starttag(self, tag, attrs):
            d = dict(attrs)
            if "id" in d:
                if d["id"] in self.ids:
                    self.dup_ids.append(d["id"])
                self.ids.add(d["id"])
            if tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
                self.cur_h = int(tag[1])
                self.headings.append(self.cur_h)
            if tag == "title":
                self.in_title = True
            if tag == "a" and "href" in d:
                self.hrefs.append(d["href"])
            if "src" in d:
                self.srcs.append(d["src"])
            if "srcset" in d:
                for part in d["srcset"].split(","):
                    url = part.strip().split(" ")[0]
                    if url:
                        self.srcs.append(url)
            if tag == "img":
                self.imgs.append(d)
            if tag == "meta":
                self.metas.append(d)
            if tag == "link":
                self.links.append(d)
            if tag == "pre":
                self.pres.append(d)
            if tag == "main":
                self.mains.append(d)
            if tag in ("div", "span") and "aria-label" in d and not d.get("role"):
                self.prohibited_aria.append((tag, d))
            if tag == "ul" and ("aria-label" in d or "shortcut-strip" in d.get("class", "").split()):
                self.labeled_lists.append(d)
            if tag == "button" and "data-copy-text" in d:
                self.copy_buttons.append(d)
            if tag == "summary" and "faq-q" in d.get("class", "").split():
                self.in_faq_q = True
                self.cur_faq_q = ""

        def handle_endtag(self, tag):
            if tag == "title":
                self.in_title = False
            if tag == "summary" and self.in_faq_q:
                self.in_faq_q = False
                self.faq_questions.append(" ".join(self.cur_faq_q.split()))

        def handle_data(self, data):
            if self.in_title:
                self.title += data
            if self.in_faq_q:
                self.cur_faq_q += data

    idx_p = SiteHTMLParser()
    idx_p.feed(site_index)
    check("site/index.html has non-empty <title>", bool(idx_p.title.strip()))
    check("site/index.html has no duplicate IDs", not idx_p.dup_ids, str(idx_p.dup_ids))
    check("site/index.html has a single H1", idx_p.headings.count(1) == 1, str(idx_p.headings))
    idx_skips = [(a, b) for a, b in zip(idx_p.headings, idx_p.headings[1:]) if b > a + 1]
    check("site/index.html heading hierarchy does not skip levels", not idx_skips, str(idx_skips))

    meta_by_name = {m.get("name"): m.get("content", "") for m in idx_p.metas if m.get("name")}
    meta_by_prop = {m.get("property"): m.get("content", "") for m in idx_p.metas if m.get("property")}
    check("site/index.html has meta description", len(meta_by_name.get("description", "").strip()) >= 50)
    check("site/index.html has mobile viewport", "width=device-width" in meta_by_name.get("viewport", ""))
    canonical_links = [l.get("href") for l in idx_p.links if l.get("rel") == "canonical"]
    check("site/index.html canonical matches GitHub Pages URL", canonical_links == [site_origin], str(canonical_links))
    llms_alt = [l for l in idx_p.links if l.get("rel") == "alternate" and l.get("type") == "text/plain" and l.get("href") == "./llms.txt"]
    check("site/index.html exposes <link rel=\"alternate\" type=\"text/plain\" href=\"./llms.txt\">", bool(llms_alt))
    for prop in ("og:type", "og:url", "og:title", "og:description", "og:image", "og:image:alt"):
        check(f"site/index.html defines {prop}", bool(meta_by_prop.get(prop, "").strip()))
    for name in ("twitter:card", "twitter:title", "twitter:description", "twitter:image", "twitter:image:alt"):
        check(f"site/index.html defines {name}", bool(meta_by_name.get(name, "").strip()))
    for img_key, val in (("og:image", meta_by_prop.get("og:image", "")), ("twitter:image", meta_by_name.get("twitter:image", ""))):
        rel = val[len(site_origin):] if val.startswith(site_origin) else ""
        check(f"site/index.html {img_key} points to built asset", bool(rel) and os.path.exists(os.path.join(site_out, rel)), val)

    icon_types = {(l.get("rel"), l.get("type", ""), l.get("href", "")) for l in idx_p.links}
    check("site/index.html has SVG and PNG favicons + apple-touch-icon",
          any(r == "icon" and t == "image/svg+xml" for r, t, _ in icon_types)
          and any(r == "icon" and t == "image/png" for r, t, _ in icon_types)
          and any(r == "apple-touch-icon" for r, _, _ in icon_types),
          str(icon_types))

    # Local assets and anchors in site/index.html
    for link_el in idx_p.links:
        href = link_el.get("href", "")
        if href.startswith("./"):
            check(f"site/index.html link {href} exists in built site", os.path.exists(os.path.join(site_out, href[2:])))
    for src in idx_p.srcs:
        if src.startswith("./"):
            check(f"site/index.html asset {src} exists in built site", os.path.exists(os.path.join(site_out, src[2:])))
    for href in idx_p.hrefs:
        if href.startswith("#"):
            check(f"site/index.html anchor {href} exists", href[1:] in idx_p.ids)
        elif href.startswith("./") and href != "./":
            check(f"site/index.html local href {href} exists in built site", os.path.exists(os.path.join(site_out, href[2:])))

    # Screenshots ship as WebP next to their PNG source. Same pixel size, and the page uses the WebP:
    # the PNGs are 1.0 to 1.4 MB each and made mobile LCP 7 to 11 s. Regenerate a stale one with
    # cwebp -q 90 -sharp_yuv docs/images/NAME.png -o docs/images/NAME.webp
    def webp_size(path):
        d = open(path, "rb").read(40)
        if d[:4] != b"RIFF" or d[8:12] != b"WEBP":
            return None
        kind = d[12:16]
        if kind == b"VP8X":
            return (1 + int.from_bytes(d[24:27], "little"), 1 + int.from_bytes(d[27:30], "little"))
        if kind == b"VP8 ":
            return (struct.unpack("<H", d[26:28])[0] & 0x3FFF, struct.unpack("<H", d[28:30])[0] & 0x3FFF)
        if kind == b"VP8L":
            b = int.from_bytes(d[21:25], "little")
            return ((b & 0x3FFF) + 1, ((b >> 14) & 0x3FFF) + 1)
        return None
    for shot in ("hero-light", "hero-dark", "details-light", "details-dark", "prompts-light", "prompts-dark"):
        png, webp = f"docs/images/{shot}.png", f"docs/images/{shot}.webp"
        png_size = struct.unpack(">II", open(png, "rb").read(24)[16:24]) if os.path.exists(png) else None
        got = webp_size(webp) if os.path.exists(webp) else None
        check(f"{webp} matches {png} pixel size", got is not None and got == png_size, f"webp={got} png={png_size}")
        check(f"{webp} is under 300 KB", os.path.exists(webp) and os.path.getsize(webp) < 300_000,
              f"{os.path.getsize(webp) if os.path.exists(webp) else 0} bytes")
        check(f"site/index.html shows {shot}.webp, not the PNG",
              f"./images/{shot}.webp" in idx_p.srcs and f"./images/{shot}.png" not in idx_p.srcs)
    hero_imgs = [i for i in idx_p.imgs if i.get("src", "").startswith("./images/hero-")]
    check("site/index.html hero screenshot loads with high priority and not lazily",
          len(hero_imgs) == 1 and hero_imgs[0].get("fetchpriority") == "high" and "loading" not in hero_imgs[0], str(hero_imgs))

    for img in idx_p.imgs:
        decorative = img.get("aria-hidden") == "true" and img.get("alt") == ""
        check(f"site/index.html img {img.get('src')} has alt text or is decorative",
              decorative or bool(img.get("alt", "").strip()), str(img))

    # JSON-LD SoftwareApplication, WebSite, and FAQPage schemas + VERSION parity
    ld_blocks = re.findall(r'<script type="application/ld\+json">(.*?)</script>', site_index, flags=re.S)
    check("site/index.html embeds JSON-LD blocks", len(ld_blocks) >= 3, f"found {len(ld_blocks)}")
    sw_schema = None
    ws_schema = None
    faq_schema = None
    for idx_i, blk in enumerate(ld_blocks, 1):
        try:
            obj = json.loads(blk)
            check(f"site/index.html JSON-LD block {idx_i} is valid JSON", True)
            if obj.get("@type") == "SoftwareApplication":
                sw_schema = obj
            elif obj.get("@type") == "WebSite":
                ws_schema = obj
            elif obj.get("@type") == "FAQPage":
                faq_schema = obj
        except json.JSONDecodeError as exc:
            check(f"site/index.html JSON-LD block {idx_i} is valid JSON", False, str(exc))
    check("site/index.html defines SoftwareApplication, WebSite, and FAQPage JSON-LD",
          bool(sw_schema and ws_schema and faq_schema))
    if faq_schema:
        schema_qs = [
            " ".join(str(item.get("name", "")).split())
            for item in faq_schema.get("mainEntity", [])
            if item.get("@type") == "Question"
        ]
        check("site/index.html FAQPage JSON-LD matches visible FAQ questions 1:1",
              bool(idx_p.faq_questions) and schema_qs == idx_p.faq_questions,
              f"visible={len(idx_p.faq_questions)} schema={len(schema_qs)}")
    check("site/index.html keeps OS-aware notice hidden by default and includes polite live status region",
          'id="os-notice" hidden' in site_index and 'aria-live="polite"' in site_index)
    check("site/index.html includes hidden post-download next steps wired to download CTAs",
          'id="download-next-steps" hidden' in site_index
          and 'id="download-next-dismiss"' in site_index
          and 'querySelectorAll("[data-download-cta]")' in site_index
          and "downloadNext.hidden = false;" in site_index)
    check("site/index.html copy buttons define distinct data-copied-announcement messages",
          bool(idx_p.copy_buttons) and all(bool(b.get("data-copied-announcement", "").strip()) for b in idx_p.copy_buttons)
          and "announceStatus(" in site_index,
          f"found {len(idx_p.copy_buttons)} copy buttons")
    labeled_copy_buttons = [b for b in idx_p.copy_buttons if "aria-label" in b]
    check("site/index.html copy buttons with aria-label sync copied accessible name (WCAG 2.5.3 Label in Name)",
          bool(labeled_copy_buttons)
          and all(
              (b.get("data-copied-label", "Copied").lower() in b.get("data-copied-aria-label", "").lower())
              for b in labeled_copy_buttons
          )
          and 'btn.setAttribute("aria-label", copiedAriaLabel)' in site_index
          and 'btn.setAttribute("aria-label", defaultAriaLabel)' in site_index,
          str(labeled_copy_buttons))
    pages_workflow = open(".github/workflows/pages.yml", encoding="utf-8").read()
    check("pages.yml separates build and deploy jobs so failed deploy reruns do not upload duplicate artifacts",
          bool(re.search(r"^\s+build:\s*$", pages_workflow, flags=re.M))
          and bool(re.search(r"^\s+deploy:\s*\n\s+needs:\s*build\b", pages_workflow, flags=re.M)))
    if sw_schema:
        check("site/index.html JSON-LD softwareVersion matches VERSION",
              sw_schema.get("softwareVersion") == version,
              f"JSON-LD={sw_schema.get('softwareVersion')} VERSION={version}")
        check(f"site/index.html JSON-LD softwareRequirements mentions macOS {min_os_major}",
              f"macOS {min_os_major}" in str(sw_schema.get("softwareRequirements", "")),
              str(sw_schema.get("softwareRequirements")))
        if dmg_match:
            expected_dmg_url = f"https://github.com/aryarashid/vibekit/releases/latest/download/{dmg_match.group(1)}"
            check("site/index.html JSON-LD downloadUrl uses latest DMG",
                  sw_schema.get("downloadUrl") == expected_dmg_url and sw_schema.get("installUrl") == expected_dmg_url,
                  str(sw_schema.get("downloadUrl")))
            check("site/index.html CTAs link to latest DMG", expected_dmg_url in site_index)

    check("site/index.html displays current VERSION in download copy",
          f"v{version}" in site_index and f"Vibe Kit {version}" in site_index,
          f"expected v{version} and 'Vibe Kit {version}' in site/index.html")
    check("site/index.html links Privacy, Terms, Support/Issues, Troubleshooting, and CLI & MCP docs",
          "./privacy.html" in site_index
          and "./terms.html" in site_index
          and "https://github.com/aryarashid/vibekit/issues" in site_index
          and "https://github.com/aryarashid/vibekit#troubleshooting" in site_index
          and "https://github.com/aryarashid/vibekit#command-line--mcp" in site_index)
    for src_name, src_text in (("site/index.html", site_index), ("site/llms.txt", site_llms)):
        for anchor in sorted(set(re.findall(r"github\.com/aryarashid/vibekit#([\w-]+)", src_text))):
            check(f"{src_name} GitHub anchor #{anchor} exists in README", anchor in anchors, "no heading makes this anchor")

    # 404.html checks
    check("site/404.html asks search engines not to index it", '<meta name="robots" content="noindex">' in site_404)
    check("site/404.html has no canonical link", 'rel="canonical"' not in site_404)
    check("site/404.html has SVG and PNG favicons", 'favicon.svg' in site_404 and 'type="image/png"' in site_404)

    # robots.txt, sitemap.xml, site.webmanifest, llms.txt checks
    check("site/robots.txt points to sitemap.xml", f"Sitemap: {site_origin}sitemap.xml" in site_robots)
    try:
        sm_root = ET.fromstring(site_sitemap)
        locs = [el.text.strip() for el in sm_root.iter() if el.tag.endswith("loc") and el.text]
        check("site/sitemap.xml is valid XML listing the canonical URL", site_origin in locs, str(locs))
        # Each <lastmod> is the UTC date of the last commit that changed that page. A hand-kept date went stale
        # when the 1.4.15 release edited index.html and left the sitemap alone.
        shallow = subprocess.run(["git", "rev-parse", "--is-shallow-repository"], capture_output=True, text=True).stdout.strip()
        check("git history is complete enough to date sitemap pages", shallow == "false", f"is-shallow-repository={shallow!r}")
        for url in (el for el in sm_root if el.tag.endswith("url")):
            loc = next((c.text.strip() for c in url if c.tag.endswith("loc") and c.text), "")
            lastmod = next((c.text.strip() for c in url if c.tag.endswith("lastmod") and c.text), "")
            page = loc[len(site_origin):] if loc.startswith(site_origin) else loc
            source = os.path.join("site", page or "index.html")
            check(f"site/sitemap.xml {loc} has a source page", os.path.isfile(source), source)
            committed = subprocess.run(["git", "log", "-1", "--date=format-local:%Y-%m-%d", "--format=%cd", "--", source],
                                       capture_output=True, text=True, env={**os.environ, "TZ": "UTC"}).stdout.strip()
            if committed:
                check(f"site/sitemap.xml {loc} lastmod matches its last change", lastmod == committed,
                      f"lastmod={lastmod} last commit to {source}={committed}")
    except ET.ParseError as exc:
        check("site/sitemap.xml is valid XML", False, str(exc))
    try:
        manifest = json.loads(site_manifest_raw)
        check("site/site.webmanifest is valid JSON", True)
        for icon in manifest.get("icons", []):
            isrc = icon.get("src", "")
            if isrc.startswith("./"):
                check(f"site/site.webmanifest icon {isrc} exists", os.path.exists(os.path.join(site_out, isrc[2:])))
    except json.JSONDecodeError as exc:
        check("site/site.webmanifest is valid JSON", False, str(exc))
    check("site/index.html offers the Homebrew cask with a copy button",
          f'data-copy-text="{BREW_INSTALL}"' in site_index and 'id="homebrew"' in site_index
          and 'href="#homebrew"' in site_index)
    hero_html = site_index.split('id="hero-title"', 1)[-1].split("</section>", 1)[0]
    check("site/index.html hero offers the Homebrew command with a copy button",
          f'data-copy-text="{BREW_INSTALL}"' in hero_html and f">{BREW_INSTALL}</code>" in hero_html)
    check("site/llms.txt offers the Homebrew cask", BREW_INSTALL in site_llms)
    check("site/llms.txt matches current VERSION", f"Latest version: {version}" in site_llms)
    check("site/llms.txt links Privacy, Terms, and Support/Issues",
          f"{site_origin}privacy.html" in site_llms
          and f"{site_origin}terms.html" in site_llms
          and "https://github.com/aryarashid/vibekit/issues" in site_llms)

    # CSS & HTML accessibility: hide whole mobile nav landmark before it wraps/overflows, keep header wrappable
    # at 200% text scaling, clear sticky scroll-padding when header is static, ensure scrollable <pre> blocks and
    # <main> skip target are keyboard-focusable, disallow prohibited aria-label on generic div/span, and keep CTA
    # contrast >= 4.5:1 (WCAG AA).
    site_css_live = re.sub(r"/\*.*?\*/", "", site_css, flags=re.S)
    nav_hide_match = re.search(r"@media\s*\(max-width:\s*(\d+)px\)\s*\{\s*\.site-nav\s*\{\s*display:\s*none;", site_css_live)
    check("site/styles.css hides .site-nav landmark on narrow viewports (>= 740px)",
          bool(nav_hide_match) and int(nav_hide_match.group(1)) >= 740,
          f"found {nav_hide_match.group(1) if nav_hide_match else 'none'}")
    check("site/styles.css allows .header-inner and .header-actions to wrap without horizontal overflow",
          bool(re.search(r"\.header-inner\s*\{[^}]*flex-wrap:\s*wrap;", site_css_live, flags=re.S))
          and bool(re.search(r"\.header-actions\s*\{[^}]*flex-wrap:\s*wrap;", site_css_live, flags=re.S)))
    short_vp_block = re.search(r"@media\s*\(max-height:\s*480px\)\s*\{((?:[^{}]|\{[^{}]*\})*)\}", site_css_live, flags=re.S)
    check("site/styles.css unsticks .site-header and clears scroll-padding-top on short landscape viewports",
          bool(short_vp_block)
          and bool(re.search(r"\.site-header\s*\{[^}]*position:\s*static;", short_vp_block.group(1), flags=re.S))
          and bool(re.search(r"html\s*\{[^}]*scroll-padding-top:\s*0\b", short_vp_block.group(1), flags=re.S)))
    check("site/styles.css uses a single sticky header scroll offset (scroll-padding-top without double scroll-margin-top on .section)",
          bool(re.search(r"html\s*\{[^}]*scroll-padding-top:", site_css_live, flags=re.S))
          and not bool(re.search(r"\.section\s*\{[^}]*scroll-margin-top:", site_css_live, flags=re.S)))
    check("site/styles.css styles summary:focus-visible, pre:focus-visible, and main:focus-visible",
          "summary:focus-visible" in site_css_live and "pre:focus-visible" in site_css_live and "main:focus-visible" in site_css_live)
    check("site/index.html makes every scrollable <pre> block keyboard-focusable (tabindex=\"0\")",
          bool(idx_p.pres) and all(p.get("tabindex") == "0" for p in idx_p.pres),
          str(idx_p.pres))
    check("site/index.html <main id=\"main\"> accepts programmatic focus (tabindex=\"-1\")",
          any(m.get("id") == "main" and m.get("tabindex") == "-1" for m in idx_p.mains),
          str(idx_p.mains))
    check("site/index.html labeled unordered lists preserve Safari list semantics (role=\"list\")",
          len(idx_p.labeled_lists) >= 2 and all(u.get("role") == "list" for u in idx_p.labeled_lists),
          str(idx_p.labeled_lists))
    check("site/index.html has no prohibited aria-label on generic div/span without role",
          not idx_p.prohibited_aria, str(idx_p.prohibited_aria))

    def rel_lum(hex_c):
        hex_c = hex_c.lstrip("#")
        rgb = [int(hex_c[i:i+2], 16) / 255.0 for i in (0, 2, 4)]
        lin = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in rgb]
        return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]

    def contrast_ratio(c1, c2):
        l1, l2 = rel_lum(c1), rel_lum(c2)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)

    for css_name, css_text in (("site/styles.css", site_css), ("site/404.html", site_404)):
        dark_match = re.search(r"@media\s*\(prefers-color-scheme:\s*dark\)\s*\{\s*:root\s*\{([^}]+)\}", css_text, flags=re.S)
        light_match = re.search(r":root\s*\{([^}]+)\}", css_text, flags=re.S)
        for mode, blk in (("light", light_match.group(1) if light_match else ""), ("dark", dark_match.group(1) if dark_match else "")):
            ink = re.search(r"--accent-ink:\s*(#[0-9a-fA-F]{6})", blk)
            acc = re.search(r"--accent:\s*(#[0-9a-fA-F]{6})", blk)
            hov = re.search(r"--accent-hover:\s*(#[0-9a-fA-F]{6})", blk)
            if ink and acc and hov:
                r_base = contrast_ratio(ink.group(1), acc.group(1))
                r_hov = contrast_ratio(ink.group(1), hov.group(1))
                check(f"{css_name} {mode} primary CTA contrast >= 4.5:1",
                      r_base >= 4.5 and r_hov >= 4.5,
                      f"base={r_base:.2f}:1 hover={r_hov:.2f}:1")
            else:
                check(f"{css_name} {mode} defines --accent, --accent-hover, --accent-ink", False, "missing custom property")

if fails:
    print(f"{fails} failed")
    sys.exit(1)
print("All public metadata checks passed")
EOF
