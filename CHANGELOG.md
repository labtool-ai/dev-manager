# Changelog
All notable changes to DevManager. Downloads: [Releases](https://github.com/labtool-ai/dev-manager/releases)

## 0.1.10 — 2026-12-10

### Fixed
- Memory ran away when a project printed output faster than the UI could consume it. The pipe's readability handler dispatched a `Task { @MainActor … }` per chunk, while each chunk costs the main actor a split, a disk write, an `@Observable` array update, a SwiftUI invalidation and a per-line push into the merged log stream. Producing faster than consuming piled up tasks that each retained their own copy of the output — enough to exhaust memory in seconds and freeze the window and the control API with it. A full-rebuild log or a training script's progress bar is enough to trigger it. Output now lands in a locked buffer that keeps at most one flush task in flight; past 512 KB the oldest chunks are dropped and the log says how many, rather than dropping them silently. Measured with a worst-case flood: 192 MB → 210 MB peak over 12 seconds, flat throughout.
- Log files grew without a ceiling. `maxLogLines` only bounded the in-memory array; the file itself was append-only and truncated only on start, so a long run reached 32 MB in practice — and launch read the whole thing into memory just to keep the last 5000 lines. Files are now capped at 4 MB (the tail half is kept when exceeded) and launch reads only the last 1 MB.
- Deleting a project left its log file behind, so the logs directory accumulated files nothing could ever read again.

### Changed
- Opening a project that is not running no longer looks like it is still live: its retained output is now labelled as belonging to the previous run. The logs are deliberately kept — reading what a process printed before it died is the reason they are written to disk at all.

## 0.1.9 — 2026-12-10

### Added
- Profiles on the overview page: saved combinations now get their own cards above the groups, same size as project cards. One click starts the whole combination in order — each project waits until it is actually ready before the next one starts — and stops them all when any are running. They were previously reachable only from the sidebar.
- MCP bridge 0.4.0 — 24 tools, up from 12:
  - `start_project` no longer fights over a port: it returns `error: "port_in_use"` with a `conflict` object naming the occupier (another project, or an outside pid and command) and only stops it when called again with `force: true`. This was invisible to AI tools before, which just saw a server that failed to boot.
  - `wait_ready` closes the gap between "spawned" and "answering on its port", reporting `ready` / `running` / `stopped` / `timeout` instead of making callers poll and guess.
  - `start_tag` / `stop_tag` run a whole group, `stop_profile` matches `start_profile`, and profiles can be addressed by name rather than only by id.
  - `kill_port` frees a port — gracefully when it is one of our own projects, with SIGTERM when it is an outside process.
  - Profiles became fully manageable: `create_profile` / `update_profile` / `delete_profile`, where the order of the `projects` array is the start order, and an unrecognised member fails the whole call instead of silently building a half-complete combination.
  - `get_merged_logs` exposes the interleaved stream behind the Logs tab (every line tagged with its project), which is what you want when asking whether A died because B crashed first.
  - `clear_logs`, `stop_all`, `list_tags`, and filters on `list_projects` (`tag` / `state` / `q`).
  - `get_logs` accepts a project `name`; it was the only tool that demanded an `id`, forcing a `list_projects` round-trip first.
  - Failures now set MCP's `isError`, so an "project not found" is no longer mistaken for a successful result.
- Overview page: with no project selected, the main area now shows every project as a compact card grouped by tag — name, port, live CPU/memory sparkline and an inline start/stop button, so a project runs without opening its detail view first (the command stays in the tooltip and the detail view). Group headers start or stop a whole tag on hover.
- View switcher in the title bar (overview / logs / ports / stats). Ports and Stats moved out of Settings, which is now settings only.
- Sidebar rows show live CPU and memory under the name while a project runs.

### Changed
- Native macOS look: system font for names and labels, monospace kept for ports, commands and figures. Cards sit on a page tint a clear step darker/lighter than the card surface, so they read as cards without a permanent drop shadow — the shadow is now a hover affordance only.
- Overview typography scaled up: project names 15pt, ports and status 13pt, group headers 17pt semibold, start/stop buttons 28pt. Secondary text dropped its 0.75 opacity, which had put "stopped" at 3.10:1 on the card surface (now 5.07:1).
- Status dots are 9pt and stopped is drawn as a ring rather than a filled dot, so running vs stopped survives greyscale and colour-vision differences.
- Scrollers in the overview are forced to the thin overlay style, which only appears while scrolling, instead of the legacy bars macOS falls back to when a mouse is attached.
- Running cards get a light sweeping along their border in dark mode (an `AngularGradient` rotated behind a rounded-rect stroke mask). Light mode keeps the plain border, and "Reduce Motion" replaces the sweep with a static green border.

### Fixed
- Ports were rendered through the locale's number formatter and showed up as `:8,188` / `:19,200` in the sidebar, menu bar, quick-launch palette, detail view and ports page.
- Garbled layout after changing displays or display scaling: macOS restores the saved window frame and split-view geometry, and a stale entry could describe a canvas far taller than the screen can show (seen in the wild: 1524pt split subviews inside a 560pt content area). The window then rendered a slice of that old canvas — the sidebar search field and the detail view's title row were pushed out of sight and the `path` row collided with the window title. Incompatible saved geometry is now discarded at launch, the window enforces its own minimum content size, and it is clamped back into the visible frame whenever screen parameters change.

## 0.1.8 — 2026-09-09

### Added
- Project descriptions: add a free-text note to any project in the new-project/edit sheets; shown under the tags in the detail view.
- Delete a whole group: the group's right-click / ⋯ menu can now remove every project in it after a confirmation (running ones stop first; files on disk are untouched).
- AI can read & write descriptions: MCP bridge 0.3.0 adds a note param to create_project and a new update_project tool; list_projects now returns each project's note.

### Changed
- Fresh installs start empty — no example seed projects on first launch.

## 0.1.7 — 2026-09-08

### Changed
- Add-project sheet: detected package.json scripts default to the runnable ones (dev/start/serve/preview…), the rest collapsed behind an 'all N' toggle; the sheet caps its height and scrolls internally instead of overflowing on big repos.
- Menu-bar dropdown now shows only running projects (grouped by tag) with an empty-state hint, a max height with internal scroll, and click-outside to dismiss; rebuilt on a custom status-item panel.

## 0.1.6 — 2026-07-21

### Changed
- Copying a project path now yields the full absolute path (~ expanded), ready to paste into a terminal.
- Every start/restart begins with a clean log instead of appending to the previous run; logs still remain after a process exits so you can review a crash.

### Fixed
- Buttons are fully clickable: borderless buttons only registered hits on the glyphs themselves, so the padding did nothing (most visible on the segmented controls in Settings). Now the whole area responds, with a pressed-state fade.
- Sidebar collapse state persists: collapsing a group then visiting Settings or relaunching no longer expands everything again.

## 0.1.5 — 2026-07-21

### Added
- Rename a group: right-click a sidebar group (or use its ⋯ menu) to rename it — the tag changes across every project in that group.
- Right-click and double-click on projects: context menu with start/stop, restart, edit, reveal in Finder and delete (with confirmation); double-click opens the editor, matching Profiles.
- Drag projects between groups: drop onto another group's header or a project inside it to move it there (the header highlights); drop on Untagged to clear its group. Emptied groups disappear on their own.
- ⌘F focuses the log filter for live filtering, with one-click clear.

### Changed
- URL detection now recognizes http://0.0.0.0:PORT (Flask, Docker, vite --host) and normalizes it to localhost.

## 0.1.4 — 2026-07-08

### Added
- One-click copy for path and cmd, with a checkmark confirmation.
- Smarter port-conflict dialog: jump straight to the occupying project when it's one of yours, plus a Start anyway option that lets the dev server's own port fallback take over.

### Changed
- Profiles now start as an orchestrated sequence: each project waits until it's actually ready (port up / detected) before the next one starts, with a timeout fallback — ideal for db → api → web chains.

## 0.1.3 — 2026-07-06

### Added
- Resource sparklines and alerts: live CPU/memory mini-charts in the project detail, with configurable thresholds that trigger a notification.
- Smarter LAN QR: the actual listening port is detected automatically, and the QR only appears when the server is really reachable on the LAN. Bound to localhost only? You get instructions to expose it instead of a dead QR.

### Changed
- Deeper MCP: new list_ports and health tools, incremental get_logs via a since cursor, and cpu / mem / uptime in project listings.

## 0.1.2 — 2026-07-06

### Added
- Ports page: see every listening TCP port on your machine with its process and PID, marked when it's one this app started — open it or kill it right there.

### Changed
- Quitting the app now terminates the processes it started, so nothing is left orphaned.

## 0.1.1 — 2026-07-06

### Fixed
- Usage stats no longer undercount: quitting the app used to discard the currently running session, so total runtime was short. It's now recorded on quit, and in-progress runtime counts toward the totals.

## 0.2.0 — 2026-07-04

> Historical entry: these features shipped inside the first public 0.1.0 build.

### Added
- Port conflict detection: probe the port before start, tell whether it's one of this app's projects or an external process, then stop the occupier and start — never a blind kill.
- ⌘K quick-launch palette + ⌘⌥K global hotkey: fuzzy-search projects anywhere, enter to start/stop.
- Startup profiles: name a set of projects (across tags) and start them all in order with one click.
- package.json script import: pick a folder to list its scripts, detect npm / pnpm / yarn / bun, click to add as commands.
- Merged log stream: all running projects' output in one view, color-coded per project, filterable.
- Crash / ready notifications: get a system notification when a process crashes or a port first goes ready (toggle in settings).
- LAN URL + QR: the detail view shows a LAN address and QR while running — scan on a phone on the same Wi-Fi.
- Sidebar search + drag-to-reorder; and this changelog page.

### Changed
- The stop button is now solid/inverted while running; logs force color so vite/npm ANSI output renders properly.
- The stats heatmap now fits the full width responsively; the top toolbar is steadier when toggling the sidebar.

## 0.1.0 — 2026-07-04

### Added
- First release: menu-bar + main-window, real dev-process start/stop, live log stream, neutral-gray theme.
- Port-ready detection + click-to-open in browser; auto-restart on crash; start/stop a whole tag group.
- Usage stats: launch-activity heatmap, streaks, most-used projects, CPU/mem/uptime.
- Sparkle auto-update + bilingual (中/EN) settings.
