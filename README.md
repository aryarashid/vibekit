# Vibe Kit

**Manage local dev servers by project and worktree from the macOS menu bar.**

Two coding agents started two copies of the same app. Which one is on port 3000? Vibe Kit shows the branch, worktree and launcher behind each port. Open the right preview, restart its stack or give a prompt the URL of that exact server.

It also includes:

- A **Prompts** tab for the prompts you reuse with coding agents.
- A `vibekit` command line and an MCP server, so scripts and agents can list servers, check ports and read logs.
- An optional setting that keeps a MacBook awake for a set time after you close the lid.

It is a free, open source (MIT) native Swift app. It runs on your Mac and sends no analytics.

## Install and try it

**[Download Vibe Kit for macOS (.dmg)](https://github.com/aryarashid/vibekit/releases/latest/download/Vibe-Kit.dmg)** · [Website](https://aryarashid.github.io/vibekit/) · [Release notes](https://github.com/aryarashid/vibekit/releases/latest)

Requires macOS 14 or later. The signed, notarized download supports Apple silicon and Intel.

1. Open `Vibe-Kit.dmg` and drag **Vibe Kit** into **Applications** (running from Applications enables automatic updates, lid-sleep setup, launch at login, and installing the `vibekit` link; opening directly from the disk image or Downloads shows an in-panel reminder to move it).
2. Open **Vibe Kit** from Applications. The panel opens automatically on first launch; click the **V** in the menu bar or press **⌃⌥⌘V** anytime after.
3. Type a project name or port to find a running server, or type any port number to check if it is free. Select a server and press **Return** to open it. If no dev servers appear yet, start one as you normally would and it appears automatically. Still missing? See [Troubleshooting](#troubleshooting).

### Or install with Homebrew

```sh
brew install --cask rubix-labs-hq/tap/vibekit
```

This installs the same signed release into `/Applications`. Vibe Kit then updates itself, so `brew upgrade` leaves it alone unless you pass `--greedy`.

### Try it from the terminal

The app binary doubles as the command line. With the current release installed, these work right away:

```sh
VK="/Applications/Vibe Kit.app/Contents/MacOS/VibeKit"
"$VK" --list             # what is listening, with project and branch
"$VK" port 3000          # is port 3000 free? (exit 0 free, 1 taken)
"$VK" port --next 3000   # first free port from 3000
"$VK" --help             # every command
```

To type `vibekit` instead, install the link from **Settings › Command line**. See [Command line & MCP](#command-line--mcp).

### Or build it from source

Needs macOS 14 or later and Swift 6. See [Build from source](#build-from-source) for toolchain notes.

```sh
git clone https://github.com/aryarashid/vibekit.git
cd vibekit
./scripts/install.sh
```

This builds the app, signs it ad hoc, installs it in `/Applications` (or `~/Applications`) and starts it. Source builds never check for updates.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.png">
    <img src="docs/images/hero-light.png" width="700" alt="Vibe Kit's menu bar panel with sample dev servers, port numbers, status lights and CPU traces">
  </picture>
</p>

_The screenshots use demo data._

## Workspaces

Open **Workspaces** with the stack icon on the Servers tab or ⇧⌘W. Start your frontend, API and local database as usual. Give the workspace a name, check the processes you want, then choose **Save workspace**. The list groups processes by checkout and shows the branch and linked worktree.

- **Start** runs missing members. **Restart** relaunches running members and starts missing ones. **Stop** stops matching processes. Confirm the group action in the panel. The members run independently, with no dependency ordering or automatic rollback.
- Only local processes with recoverable launch commands qualify. Keep Docker, OrbStack and system-managed services in their own managers. For a database, the panel sends its main process SIGTERM and gives it up to 15 seconds to exit before reporting failure.
- For a worker without a port, enter an absolute path to a trusted executable script under **Background workers**, one per line. Each runs in its own directory and should stay in the foreground. Worker output goes to `~/Library/Application Support/VibeKit/WorkerLogs`.
- Commands, arguments, folders, worker paths and ports are saved locally in `workspaces.json` under Vibe Kit's Application Support folder. Leave out commands with credentials in their arguments. Environment variables stay in memory.
- Check **Review these servers** for missing working folders and servers Vibe Kit saw detach from a coding agent. Review them manually. Vibe Kit never stops them just because the agent disappeared.

[Watch the short demo with sample projects](https://aryarashid.github.io/vibekit/#demo)

## What it does

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/details-dark.png">
    <img src="docs/images/details-light.png" width="820" alt="A server's details expanded, next to the Settings page">
  </picture>
</p>

- **Finds servers by port.** Vite, Next.js, Astro, Django, FastAPI, Rails, Phoenix, Go, Rust, Swift, local AI servers (Ollama, llama.cpp, vLLM, MLX LM, LiteLLM), workflow engines (Inngest, Temporal), and other frameworks, databases and services are recognized. Unclassified listeners can appear under Other Listeners.
- **Unpacks Docker and OrbStack containers.** Published ports from Docker or OrbStack containers show up as the database or service running inside each container (such as PostgreSQL or Redis with its container name), asked directly over the local Docker Unix socket while the panel is open or when running `--list`.
- **Names them by project and launcher.** Each server shows its git repository, subfolder and branch. Linked worktrees get the main repository's name and a worktree tag (showing the worktree slug when several checkouts of the same repo are running), including worktrees of a bare repository such as `app/.bare` or `app.git`. A submodule inside a worktree keeps its own name. Expanded details show which app or coding agent started the server (such as Claude Code, Ghostty or launchd).
- **Groups them.** Dev servers first, then databases (PostgreSQL, Redis, MySQL, MongoDB, MinIO and more), then services (Docker, OrbStack, Ollama, Mailpit, RabbitMQ, ngrok, Cloudflare Tunnel and more). Web UI ports come first for multi-port tools like Mailpit, MinIO and RabbitMQ, and every listening port is clickable in details.
- **Direct server actions.** Open servers in the browser (including HTTP services and admin UIs) or copy a URL or database connection string. Re-check HTTP status or skip checks for non-HTTP dev servers. Restart, stop, force quit, or stop all dev servers, and open the project folder in your editor, terminal, or Finder.
- **Restarts supported servers.** When Vibe Kit recovers the launch command, it relaunches the server in its working directory and preserves virtualenv executables. Restarted servers run in a detached session, so they stay up even if you quit or update Vibe Kit. Runner and watcher wrappers (`npm run dev`, `node --watch` with preload options such as `-r`, `--import`, `--env-file`, `--loader`, and `--inspect-port`, and Python reloaders) stay grouped with their listener so Stop ends the watcher and Restart replays the watch command. Before stopping a server, Vibe Kit verifies that its folder and executable still exist, sends `SIGTERM` (escalating to `SIGKILL` after 4 seconds), and cleans up orphaned workers in that process group without touching unrelated pipeline siblings. It reuses the original environment when available, or reads your interactive login shell (`$SHELL -ilc`) with a 6-second timeout so `PATH` updates from `nvm`, `fnm`, `mise`, or `asdf` carry over even when a background job holds stdout open. If the shell times out, Vibe Kit falls back to common tool paths and retries the shell on the next start instead of caching the fallback. Restarted servers write to a live color log inside the panel.
- **Notices crashes.** A server Vibe Kit started that exits with an error stays in the list as crashed, with its exit code and a clickable crash badge that jumps straight to its log. Crashes that happen while the panel is closed surface as a notice the next time you open it.
- **Warns about shared ports.** When two servers hold the same port (for example IPv4 and IPv6), each row tags the conflict (`shared · IPv4`, `shared · IPv6` or `shared port`), opens directly to `127.0.0.1` or `[::1]`, and offers **Stop Other on :`<port>`** in the right-click menu when both rows are non-container processes.
- **Shares to your phone.** Dev servers bound to all interfaces get a **LAN** tag, and expanded details show a network URL and a QR code.
- **Answers port questions.** Type a port number to see if it is free, or copy a `sudo lsof` command when another user or system service owns it. Type a PID, branch, launcher or container name to filter straight to it.
- **Works with any menu bar.** The panel opens in the right place when the menu bar hides itself, on the display you are using, and when the icon is hidden behind the notch. Turn **Show server count in the menu bar** on or off in Settings.

## What the lights mean

Each row starts with a status light. Every look carries one fact, so a glance down the column tells you what needs attention. Hover a port to read its light in words.

| Light | Meaning |
| --- | --- |
| Steady green | Up and answering. |
| Green with a ripple | Busy right now, using 10% CPU or more, such as compiling or reloading. |
| One green flash | Just became ready. Reload your browser. |
| Amber, breathing | Listening, but has not answered its first request yet. |
| Steady amber | Listening, but not answering HTTP. |
| Red | Answering with server errors (5xx). |
| Dim gray | Not a dev server (an app or system listener under Other Listeners). |
| Hollow gray ring | Stopped. Click to start it again. |
| Hollow red ring | Crashed, with its exit code. Click the crash badge or right-click to open its log. |

The **V** in the panel header shows the worst light across all dev servers, and the footer counts what is failing, not answering or still starting. The CPU figure turns amber at 30% and red at 80%. In dark mode the lights and traces glow a little, because neon reads as light there. With Reduce Motion turned on, the lights stay still. With Increase Contrast turned on, colors and status rings tighten for higher legibility.

## Prompts

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/prompts-dark.png">
    <img src="docs/images/prompts-light.png" width="820" alt="The Prompts tab listing pinned and most used prompts, next to the prompt editor">
  </picture>
</p>

The panel's second tab keeps the prompts you send to coding agents again and again. Press **Tab** in the panel to switch to it, or **⌃⌥⌘P** from anywhere.

- **Fast copy or paste.** Press ↩, or ⌘1 to ⌘9, to copy a prompt. Turn on **Paste into the front app when picking a prompt** in Settings and Vibe Kit pastes it for you when the panel closes. By default it then puts your previous clipboard back (**Restore clipboard after pasting**). Pasting needs Accessibility access, which macOS asks for the first time.
- **Context variables.** Prompts can include `{{url}}`, `{{port}}`, `{{branch}}`, `{{project}}` and `{{clipboard}}`. Use **Context** to choose a running dev server. Automatic mode prefers a failing server, then the newest one. If your selection stops, select a new server or switch back to Automatic.
- **Your best ones float up.** Pin the ones you always want on top. The rest are ordered by how often and how recently you used them, and the bar on the left of each row shows it.
- **Save from anywhere.** Select text in any app, then right-click and choose **Services › Add to Vibe Kit**. Or press **New**, or save what is on the clipboard.
- **A file you own.** Prompts live in `~/Library/Application Support/VibeKit/prompts.json`, readable and sorted, so you can edit it by hand or keep it in your dotfiles. Changes made outside Vibe Kit show up the next time the panel opens.

## Stay awake with the lid closed

Agents and builds stop when a MacBook sleeps, and it sleeps the moment the lid closes. Turn on **Stay awake after closing the lid** in Settings and pick how long: 15, 30 or 45 minutes, or an hour. The screen goes dark as usual, work keeps running, and the Mac goes to sleep when the time is up.

- **Low-battery cutoff.** On battery at 15% or less, it stops holding the Mac awake (sleeping at once if the lid is closed). A wake later with the lid still closed does not start the timer again.
- **Sleeps when idle with the lid open.** While the lid is open, Vibe Kit still lets macOS sleep on its own idle timer when nothing else keeps the Mac awake.
- **Docked stays docked.** With an external display, the Mac works with the lid closed as before, and the timer never sends it to sleep.
- **Optional hotspot reconnect.** Turn on **Reconnect to my iPhone's hotspot** while lid-sleep stay-awake is enabled so Vibe Kit can try to reconnect through your own iPhone's Personal Hotspot if Wi-Fi is on but disconnected with no wired network and at least 2 minutes left. While on that hotspot, the panel footer shows an indicator and Settings includes a **Wi-Fi Settings** shortcut to switch back. This is off by default and can use cellular data. Optional experimental feature; availability depends on macOS version.
- **Administrator setup.** Move Vibe Kit to Applications first, then turn the setting on to install the privileged helper (asks once for an administrator password). If an app update includes a newer helper, **Settings › Lid sleep** shows **Update** while the previous helper keeps working. To uninstall the helper, switch the setting off and choose **Remove** before deleting the app.

## Updates and source builds

Releases after 1.3.0 keep themselves up to date: Vibe Kit checks GitHub once a day, downloads an update in the background and installs it when the app next quits or restarts. Change **Check for updates automatically** and **Download and install automatically** under Settings › Updates, or pick **Check for Updates…** from the menu bar icon's right-click menu. Copies of 1.3.0 or older need one manual download.

### Build from source

You need macOS 14 or later and Swift 6 (Xcode 16 or later, or the Command Line Tools). On macOS 27 the build script uses Xcode, because the Command Line Tools alone lack the SwiftUI macros the app needs.

```sh
git clone https://github.com/aryarashid/vibekit.git
cd vibekit
./scripts/install.sh
```

The script builds a release binary, wraps it in `Vibe Kit.app`, signs it ad hoc, copies it to `/Applications` (or `~/Applications`) and starts it. To build without installing, run `./scripts/build-app.sh`. Set `UNIVERSAL=1` for a binary that runs on Apple silicon and Intel.

Vibe Kit turns **Launch at login** on the first time it opens from Applications. Change it anytime in Settings or by right-clicking the menu bar icon.

To uninstall, remove the optional lid-sleep helper and `vibekit` command-line link in Settings first if you enabled them, then quit Vibe Kit and delete the app. It keeps a little state and your prompts in `~/Library/Application Support/VibeKit` and the logs of servers it started in `~/Library/Logs/VibeKit`.

## Keyboard

| Key | Action |
| --- | --- |
| ⌃⌥⌘V | Open or close the panel from anywhere |
| ⌃⌥⌘P | Open the Prompts tab from anywhere |
| Tab | Switch between Servers and Prompts |
| Type | Filter by port, project, framework, branch, launcher, container, command or PID |
| ↑ ↓ | Move between rows |
| ↩ | Open in the browser, copy a database URL, toggle details, or start a stopped server |
| ⌘1 to ⌘9 | Activate the first nine running servers in list order |
| →, ← | Toggle or collapse server details (when search is empty) |
| ⌘R | Restart |
| ⌘⌫ | Stop the selected server when search is empty (deletes to line start while typing) |
| ⇧⌘C | Copy URL |
| ⌘O, ⌘T | Open in editor, open in terminal |
| ⌘, | Settings |
| ⌘Q | Quit, from any page |
| Esc | Clear the filter, collapse details, go back from Settings, Logs or the prompt editor, or close the panel |

`Esc` works from any focused control in the panel, including buttons and selectable detail text.

In the Prompts tab, ↩ and ⌘1 to ⌘9 use a prompt, ⌘N makes a new one, ⌘E edits, ⌘P pins or unpins, ⇧⌘C copies without closing, ⌘⌫ deletes the selected prompt when search is empty, and ⌘Z undoes a delete for 5 seconds (10 seconds with VoiceOver). In the prompt editor, ⌘↩ or Esc saves and returns to the list. Standard editing shortcuts (⌘C, ⌘V, ⌘X, ⌘A, ⌘Z, ⇧⌘Z) work in search fields, the prompt editor and the log viewer.

Right-click any server or prompt for every action in one menu. Right-click the menu bar icon for Open Vibe Kit, Check for Updates…, Stay Awake on Lid Close (on MacBooks), Launch at Login, Show Logs Folder and Quit Vibe Kit.

### VoiceOver and keyboard navigation

- Arrow keys (`↑ ↓`) keep focus in the search field while announcing each highlighted row's label and position (for example, `storefront, Next.js, port 3000, 2 of 5`) in both Servers and Prompts, and `→` / `←` announce expanding or collapsing server details.
- Section headers read as one heading with their count (for example, `Recently Stopped, 3`), the header mark announces overall dev-server status, footer summaries read as a single status readout, footer lid-sleep and hotspot indicators announce their status (including helper updates) with a hint that they open Settings, expanded detail rows name their field (`URL`, `Network URL`, `Folder`, `Command`, `Container`), and the prompt editor names its text area (`Prompt text`) separately from the optional title field.
- Rows act as buttons with a hint describing their primary action, speak plain-English worktree and shared-port states (`worktree <slug>`, `shared port, IPv4`), and expose VoiceOver custom actions without duplicating the primary action: open, copy URL, show or hide details, logs, restart and stop on servers; start, logs and remove on stopped servers; use, copy, pin, edit and delete on prompts (with a hint saying whether activating copies or pastes).
- Toasts and prompt pin, unpin, delete, and restore actions are announced while the panel is open. When VoiceOver is on, **Stop All** extends from 3 seconds to 10 seconds and prompt delete **Undo** extends from 5 seconds to 10 seconds. Reduce Motion turns off status-light and panel animations. macOS Increase Contrast raises text and chip contrast to WCAG AAA (7:1), raises status lights to 4.5:1 with thicker rings, strengthens the prompt usage meter, and adds crisp outlines on controls and cards.

## Light on your Mac

Vibe Kit is written in Swift and asks the kernel directly through `libproc`. The listener scanner does not shell out to `lsof` or `ps`.

- While the panel is closed it scans every 4 seconds, with timer leeway so macOS can batch wakeups. Each scan checks new processes and known listeners, with a full sweep every 30 seconds.
- While the panel is open it scans every 1.5 seconds, so the traces stay live.
- The panel's live views are built when it opens and released when it closes. An empty hosting view is reused to avoid repeatedly setting up AppKit and SwiftUI. Vibe Kit warms it invisibly after launch, so the first real open is quick. Opening and closing have no animation delay.
- The status lights animate with Core Animation, which the window server runs on its own. Vibe Kit does no work per frame.
- Each dev server gets one `GET /` to read its page title and status, not a poll, because frameworks like Next.js compile on every request. If a server does not answer yet, Vibe Kit tries again a few times while the panel is open.

Measure it on your own machine:

```sh
"/Applications/Vibe Kit.app/Contents/MacOS/VibeKit" --bench 40          # panel closed
"/Applications/Vibe Kit.app/Contents/MacOS/VibeKit" --bench 40 --open   # panel open
```

## Privacy

Vibe Kit runs locally using your Mac's process and port data, with no analytics or usage tracking. Release builds with automatic updates enabled check GitHub for updates and send no system profile or personal identifiers. You can turn update checks off under Settings › Updates, and source builds never check. To restart a server, Vibe Kit reads process environment variables in memory only and does not write them to disk, log them, or display them. See the [Privacy Policy](https://aryarashid.github.io/vibekit/privacy.html) and [Terms of Use](https://aryarashid.github.io/vibekit/terms.html).

## Command line & MCP

Install the `vibekit` symlink from **Settings › Command line** (links `~/.local/bin/vibekit`, or `/usr/local/bin/vibekit` if writable and no user link exists). If the link folder is not on your shell `PATH` yet, Settings offers a ready-to-copy command to add it. If you later move the app to Applications, Vibe Kit repairs a stale link automatically at launch, or you can click **Repair** in Settings. You can also invoke the app binary directly:

```sh
vibekit                                              # open the Vibe Kit app
vibekit --list [--all] [--cpu] [--json]              # servers as a table or JSON (--cpu samples 300 ms)
vibekit port <N> [--json]                            # check port availability and owner (alias: --port; exit 0 free, 1 taken)
vibekit port --next <N> [--json]                     # find the next free port starting at N
vibekit stop <target> [--json]                       # stop by port, PID, or project/title (exit 2 if ambiguous)
vibekit restart <target> [--json]                    # restart in a detached session and capture logs (exit 2 if ambiguous)
vibekit logs <target> [--tail N]                     # print the last N clean log lines (default 50; exit 2 if ambiguous)
vibekit prompt [query] [--server <target>] [--json]                      # list prompts, or expand and print the best match
vibekit --toggle [servers|prompts] [--query <text>]  # open or filter the running panel (Raycast, Alfred, scripts)
vibekit --mcp [--allow-control]                      # stdio MCP server for coding agents
vibekit --bench [sec] [--open]                       # measure scan cost (default 40 s)
vibekit --snapshot out.png [options]                 # render the panel to a PNG without opening it
vibekit --version                                    # print the version
vibekit --help, -h                                   # print every command
```

- **`--toggle`** requires Vibe Kit to already be running.
- **Shared ports & AirPlay Receiver.** A port target names the server `--list` shows on that port: an app or system listener sharing it, such as macOS AirPlay Receiver (`ControlCenter`) on 5000 and 7000, does not make it ambiguous, and you can still name that listener by its PID or a port only it holds. URLs from `--list --json` and `list_servers` use `127.0.0.1` or `[::1]` when such a listener shares the port, as the panel does.
- **Project names & hidden listeners.** A project or folder name names the server `--list` shows, not a language server or MCP server that an editor or agent runs in the same folder. `stop`, `restart`, `logs` and the MCP tools ignore those hidden listeners when a listed server matches, and `logs <project>` still finds a stopped server's log while one is running. A hidden listener can still be named by its own name or PID.
- **Full names first.** A name matches any server whose name or folder contains it, but a name given in full wins: with `web` and `web-admin` both running (or both stopped), `vibekit stop web` and `logs web` pick `web`, while `vibekit stop admin` still picks `web-admin`. Two servers with the same full name, such as two checkouts of one repository, stay ambiguous.
- **Restarts & crash logs.** `restart` (and MCP `restart_server`) returns as soon as the new server opens a port, or after 10 seconds if it is still starting. If the new server exits before listening, the command fails (exit 1 on the CLI, `{"error": ...}` with `--json`, `isError: true` over MCP) with its exit code, log file path, and last 5 lines of output. The crash log stays readable with `vibekit logs <port>` (or `read_server_logs`) for 24 hours. A launcher that forks into the background and exits (`mongod --fork`, `memcached -d`) counts as restarted once the port is held again. `logs` then reads the forked server's output by port or PID, and `--json` reports the running PID.
- **Automatic cleanup.** Each CLI or MCP restart drops expired headless entries (no longer running and either older than 24 hours or missing their log file) from `managed.json` while leaving running servers and panel-owned entries intact, and prunes unreferenced logs in `~/Library/Logs/VibeKit` by the panel's rule (keeping at most the newest 50 logs under 30 days old, plus every log referenced by the registry or Recently Stopped; pruning is skipped if `recents.json` cannot be read).
- **Reading logs.** `logs` reads output from servers Vibe Kit started or restarted (including stopped or crashed ones) and strips terminal escape sequences. If a stopped server has multiple recorded logs sharing the same project folder and port, `logs` and `read_server_logs` return the most recently modified log, while matches across different folders or ports stay ambiguous (exit 2 on the CLI, `isError: true` over MCP).
- **Prompt expansion.** `prompt <query>` expands `{{url}}`, `{{port}}`, `{{branch}}`, `{{project}}` and `{{clipboard}}` using the most recently started dev server and your clipboard. Use `vibekit prompt review --server 5173` to select a port, PID or project explicitly. Ambiguous targets fail with exit 2.

### MCP tools

With `--mcp`, coding agents (Claude Code, Codex, Cursor and others) can call Vibe Kit over stdio. Control tools require `--allow-control`.

| Tool | Arguments | What it does |
| --- | --- | --- |
| `list_servers` | `include_other` (bool), `include_cpu` (bool) | List local servers as JSON with saved workspace names (`workspaces`) and a `directoryMissing` flag, optionally including Other Listeners and sampled CPU. Uses explicit `127.0.0.1` or `[::1]` URLs when another listener shares the port (such as AirPlay Receiver on 5000 or 7000). |
| `check_port` | `port` (int, required), `next_free` (bool) | Check port availability and owner, or find the next free port. |
| `probe_server` | `port` (int, required), `host` (string, default `localhost`) | Read HTTP status, page title and HTTPS flag from a local host. Pass `127.0.0.1` or `::1` on shared ports (such as AirPlay Receiver on 5000 or 7000) so `localhost` does not reach the other listener. Refuses remote hosts. |
| `read_server_logs` | `target` (string, required), `tail_lines` (int, default `50`) | Read the last clean log lines of a server Vibe Kit started or restarted (newest run if stopped). |
| `list_prompts` | `query` (string) | Search saved prompts by title and text; returns raw templates without reading the clipboard. |
| `stop_server` (`--allow-control`) | `target` (string, required) | Stop a server by port, PID or project/title. Refuses containers. |
| `restart_server` (`--allow-control`) | `target` (string, required) | Restart a server in a detached session, wait up to 10 s for a port, and fail with recent log lines if it exits first. Refuses containers, missing folders, missing executables and servers without a launch command. |

Each tool describes itself to the client: a title, what every argument means, and whether it only reads. The five tools without `--allow-control` are marked read-only, so a client that honors MCP tool annotations can run them without asking, and `stop_server` and `restart_server` are marked destructive. On connect, the server also sends short instructions on when to call each tool.

To connect an agent, register the app binary as a stdio server. The full path works even without the `vibekit` link:

```sh
claude mcp add vibekit -- "/Applications/Vibe Kit.app/Contents/MacOS/VibeKit" --mcp   # Claude Code
codex mcp add vibekit -- "/Applications/Vibe Kit.app/Contents/MacOS/VibeKit" --mcp    # Codex
```

Other clients, such as Cursor, take the same command in their MCP config file:

```json
{
  "mcpServers": {
    "vibekit": {
      "command": "/Applications/Vibe Kit.app/Contents/MacOS/VibeKit",
      "args": ["--mcp"]
    }
  }
}
```

Add `--allow-control` after `--mcp` only if you want the agent to stop and restart servers. If you installed the app in `~/Applications`, change the path to match.

`--snapshot out.png --demo` renders sample servers and prompts instead of yours, which is how the screenshots above are made.

## Troubleshooting

**A server I started is not in the list.**

- Type its port number in the panel. Vibe Kit says whether the port is free and, if not, which process holds it.
- Vibe Kit lists only processes your macOS user owns. A server started with `sudo`, or by another user or a system service, does not appear. Typing its port offers a `sudo lsof` command you can copy to find it.
- Listeners Vibe Kit does not recognize go under **Other Listeners**, which is folded away by default. Searching shows them, or turn on **Show other listeners (apps and system services)** in Settings. In the terminal, `vibekit --list --all` includes them.
- A test run that opens a port is listed under Other Listeners as **Test Runner**, not as a dev server, and is not kept in Recently Stopped. This covers Vitest, Jest, Playwright, Mocha, `node --test`, `bun test`, `deno test`, pytest, unittest, Django's `manage.py test`, `cargo test` and `go test`. A server that a test starts as its own process, such as Playwright's `webServer`, is still listed as a dev server.
- If your framework lands in Other Listeners, [open an issue](https://github.com/aryarashid/vibekit/issues) that says how you start it.

**Port 5000 or 7000 returns HTTP 403 on `localhost`, or shows a `shared · IPv4` tag.** macOS AirPlay Receiver (`ControlCenter`) listens on ports 5000 and 7000 on every address, so `http://localhost:5000` can reach ControlCenter over IPv6 (403) instead of a dev server bound to `127.0.0.1:5000`. Vibe Kit handles shared listeners automatically. The panel, `--list --json`, and MCP `list_servers` return `http://127.0.0.1:5000` (or `http://[::1]:5000`), and `vibekit stop`, `restart`, `logs`, and MCP target your listed server on `5000` instead of reporting ambiguity (you can still target ControlCenter by PID). When calling MCP `probe_server` on a shared port, pass `host: "127.0.0.1"` (or `"::1"`) from `list_servers`. To free ports 5000 and 7000 system-wide, turn off AirPlay Receiver under **System Settings › General › AirDrop & Handoff**.

**⌃⌥⌘V or ⌃⌥⌘P does nothing.** Check **Settings › General** to make sure **Open Servers from anywhere** or **Open Prompts from anywhere** is on. If another app already uses that shortcut, Settings says so under the shortcut toggles. Click the **V** in the menu bar (or reopen Vibe Kit from Spotlight or Finder if the icon is behind the notch), or free the shortcut in the other app and toggle it off and on in Settings or relaunch Vibe Kit.

**Docker or OrbStack shows as one row instead of its containers.** Vibe Kit asks the Docker socket for containers while the panel is open or when running `--list`. It looks at `DOCKER_HOST` (when `unix://`), `~/.orbstack/run/docker.sock`, `/var/run/docker.sock` and `~/.docker/run/docker.sock`. If none answers, the runtime appears as a single listener. Check that Docker or OrbStack is running.

**Restart is missing or refused for a server.** Vibe Kit restarts a server only when it can recover the command that started it. Containers are restarted by Docker or OrbStack, not by Vibe Kit. A standalone server that rewrote its own process title (for example Node's `process.title = "api"`) without a runner above it cannot be safely replayed. Restart is hidden in the panel and `vibekit restart` / `restart_server` report `"No launch command"` while leaving the running server alone; starting through a runner such as `npm start` lets Vibe Kit replay the runner instead. If the working folder no longer exists on disk (tagged `deleted dir`, such as a removed git worktree) or the runtime binary is missing from its old path and `PATH`, Vibe Kit refuses to restart in the panel, `vibekit restart`, and MCP `restart_server` while leaving the server running. Otherwise, stop the server and start it again from your terminal.

**`Could not find <binary> on PATH` when restarting or starting a stopped server.** When a server's original environment is not in memory (such as starting from Recently Stopped after a relaunch), Vibe Kit reads your interactive login shell (`$SHELL -ilc`) with a 6-second timeout. Background jobs started by an rc file do not drop the environment. If a binary managed by `nvm`, `fnm`, `mise`, or `asdf` is missing, your shell rc file likely hung past 6 seconds (for example waiting on an interactive prompt or slow network call). Vibe Kit then falls back to its default `PATH` (`/opt/homebrew/bin`, `/opt/homebrew/sbin`, `/usr/local/bin`, `~/.local/bin`, `~/.bun/bin`, `~/.cargo/bin`, `~/.deno/bin`, `~/go/bin`, `~/.volta/bin`). Make sure your rc file finishes non-interactively within 6 seconds and exports your tool paths, then start the server again. A read that timed out is not kept, so the next start reads your shell again; a read that worked is kept until Vibe Kit quits.

**Updates are off, or lid sleep asks to move Vibe Kit to Applications.** Opening `Vibe Kit.app` straight from the mounted `.dmg` or leaving it in Downloads (where macOS runs it from a read-only translocated path) disables automatic updates, lid-sleep helper setup, first-run launch at login, installing or repairing the `vibekit` command-line link, and stale link auto-repair. Drag **Vibe Kit** into `/Applications` (or `~/Applications`) and open it from there. Local source builds also keep updates off; **Settings › Updates** shows why.

**`vibekit restart` or `restart_server` fails with an exit code or "exited before it opened a port."** The replacement server exited before opening a listening port (for example because of a syntax or config error). The error includes the log file path and the last 5 lines of output. Run `vibekit logs <port>` (or MCP `read_server_logs`) to inspect the full recorded log.

**`vibekit logs` says "No recorded log."** Vibe Kit captures logs only for servers it started or restarted (from the panel, `vibekit restart`, or MCP `restart_server`). A server started directly in your terminal writes to that terminal instead.

**`vibekit: command not found` or `no such file or directory`.** The link from **Settings › Command line** usually goes in `~/.local/bin`, which a new Mac does not have on its `PATH`. Add it, then open a new terminal:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

Or call the app binary by its full path, as in [Try it from the terminal](#try-it-from-the-terminal).

If you installed the link and then moved Vibe Kit (for example from Downloads to Applications), the old link points at nothing. Vibe Kit repairs a stale link the next time it opens from Applications, and **Settings › Command line** offers **Repair** in the meantime. If you copied Vibe Kit instead of moving it and left the old copy behind, Settings treats the link as belonging to another copy; delete the old copy so Vibe Kit can repair it, or remove the symlink and click **Install**.

**My agent cannot see Vibe Kit's tools.** Check that the path in the agent's MCP config matches where the app is (`/Applications` or `~/Applications`), then restart the agent. If you used `vibekit` instead of the full app path, GUI clients (such as Cursor) may not have `~/.local/bin` on their `PATH`, or the link may be stale after moving the app; switch to the full app path or click **Repair** in **Settings › Command line**. Run the same command yourself to see any error. It should wait silently for input; press ⌃C to quit. If only `stop_server` and `restart_server` are missing, add `--allow-control` after `--mcp`.

## Development

```sh
swift build                    # debug build
swift test                     # core tests plus native panel layout, focus and lifecycle tests
swift run VibeKit              # run from the terminal
./scripts/screenshots.sh       # render the README images and the social preview card from demo data
swift scripts/make-icon.swift build   # redraw the app icon (copy build/icon-512.png to assets/icon.png)
```

`VibeKitCore` holds the scanner, classifier and process control, with no UI. `VibeKit` is the AppKit and SwiftUI app. `VibeKitLidCore` and `VibeKitLidHelper` implement the optional lid-sleep daemon.

`docs/images/social-preview.png` is the card shown when someone shares a link to this repository. `scripts/test-public-metadata.sh` checks its size along with docs links, image alt text, app metadata, and CLI/MCP/Settings/prompt documentation sync.

Issues and pull requests are welcome. If Vibe Kit does not recognize your framework, open an issue describing how you start that server. If you include CLI output, redact private paths and project names.

## License

MIT. See [LICENSE](LICENSE).
