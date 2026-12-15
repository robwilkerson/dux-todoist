# dux-todoist

A Dux bar plugin that puts Todoist tasks one click away, the way Apple Reminders
does: a **bar pill** showing the Todoist mark, whose **popout** lists open tasks
grouped as Overdue, Today, Tomorrow, This Week, Next Week, and Later, as far
as the next N days reach. It replaces Todoist's tray
icon and window-only view; it is not a Todoist client. Tasks can be added
(Todoist's own quick-add parsing) and completed; editing hands off to the
Todoist app via the popout's "Open Todoist" button. Issue #1
holds the original scoping; it planned a desktop widget and a count, both since
dropped by the owner in favor of the popout.

Dux is DankMaterialShell's new name. The installed shell still uses the old
names: CLI `dms`, source `/usr/share/quickshell/dms/`, plugins loaded from
`~/.config/dms/plugins/<id>`. Treat "DMS" in older docs and sibling repos as Dux.

## Stack

QML (Qt 6 / Quickshell) only. No build step, no package manager, no test
framework. Data comes from Todoist API v1 (`https://api.todoist.com/api/v1/`).
`just` runs the dev loop, mirroring `dms-protonvpn`.

The `qs.*` imports (`qs.Common`, `qs.Services`, `qs.DCommon.Widgets`,
`qs.Modules.Plugins`) resolve only inside the Dux runtime; their source is in
`/usr/share/quickshell/dms/`, not this repo. Names like `Theme`, `SettingsData`,
`I18n`, and `StyledText` come from them. They are never undefined, and need no
`typeof` guards or local stubs.

## Hard Constraints

- **Plugin id is `todoist`.** Registry ids are camelCase, no hyphens. The
  installed directory name must match the id.
- **Bar widget only.** One capability, `"dankbar-widget"`; no desktop surface.
- **Two enables.** Placing the pill in the bar is not enough; without
  `{"todoist":{"enabled":true}}` in `plugin_settings.json` it silently never loads.
- **The API token lives in the Secret Service**, stored and read with
  `secret-tool` (attribute `application dux-todoist`), so it works with
  gnome-keyring, KWallet, or KeePassXC. Never write it to plugin settings:
  `~/.config/dms` is often a dotfiles repo. `secret-tool store` reads stdin to
  EOF, so close stdin after writing; never send a trailing newline. No keyring
  means a visible error, never a plaintext fallback.
- **Days ahead is a setting** (`daysAhead`, 1 = today), expressed as the filter
  query `due before: +N days`, not date math in QML. Verified: `+1` returns
  overdue plus today. Task endpoints return only open tasks.
- **Requests run one `curl` process each, never `XMLHttpRequest`.** Qt pools
  a single HTTP/2 connection that goes dead after a logout, suspend, or VPN
  toggle, and `Connection: close` can't prevent it (#36). The token goes to
  curl on stdin as config, never in argv.
- **Find and launch Todoist through its desktop entry**
  (`DesktopEntries.heuristicLookup("com.todoist.Todoist")`), never a `todoist`
  binary: the Flatpak puts none on `PATH`. The app is single-instance, so a
  second launch raises the existing window. No IPC.
- **The app is optional.** Listing, adding, and completing go through the API;
  only "Open Todoist" needs the app, so that button hides when the entry is
  missing and nothing else changes. The Flatpak is x86_64 only, so this is
  what keeps the plugin usable on aarch64.
- **Icon is Todoist's own mark** (SVG in the repo), never a Material icon.
- **Size bar content with `Theme.barIconSize(...)`**, never `Theme.iconSize`.
  Colors come from `Theme.*`, no literals.
- **A settings pane declares `pluginId: "todoist"` itself.** Bar widgets get it
  injected; `PluginSettings` requires it and injects nothing.
- **Keep the popout ignorant of Todoist's response shapes.** A move to CalDAV via
  dcal is possible. `components/TodoistClient.qml` maps API data to plain task
  objects; build no provider abstraction until that move is real.

## Dev Loop

No tests. Verify in the running shell. DMS loads plugins from
`~/.config/dms/plugins/todoist`, so that path must symlink to this clone or edits
are silently ignored. `plugins reload` only cache-busts the entry file: after
editing anything it imports, or `plugin.json`, restart the shell. Trust
`journalctl --user -n 30 | grep -E 'Plugin|component error'` over
`dms ipc call plugins list`. `dms-protonvpn`'s CLAUDE.md and justfile document
these traps in depth; copy its justfile recipes rather than reinventing them.

## Related Projects

Read on-demand; never preload at session start.

- **Reference** [`dankscale`](https://github.com/AvengeMedia/dankscale) — the
  structural model for a bar pill. Consult before inventing a pattern.
- **Reference** `~/Development/lookout-software/dms-protonvpn`, `dms-caffeinate`,
  `dms-distro-menu` — sibling plugins by the same author. Justfile, README shape,
  `.gitignore`, and `.claude/` conventions follow theirs.

## Integrations

- Repo `robwilkerson/dux-todoist` on GitHub. Issues live there. No CI;
  PRs get an automated review from PR-Agent on GPT-5.2
  (`.github/workflows/ai-review.yml`), which reads this file as its review
  rules. Keep project rules here rather than in reviewer configs.
- Todoist API v1 docs: https://developer.todoist.com/api/v1/. Auth is a personal
  token from Settings → Integrations → Developer, sent as
  `Authorization: Bearer <token>`.

This file and `.claude/` are committed and shared. `SESSION_CONTEXT.md` and
`.claude/settings.local.json` stay ignored. No hostnames, tokens, or one-box paths.
