# On-call Critical

A macOS menu-bar app for the person on call. It lists your Linear tickets labelled **Critical**, sends a
notification when a new one arrives, and opens a Claude session for a ticket in Ghostty with one click.

Linear owns the tickets, the `/oncall-critical` Claude skill does the triage, and Ghostty runs the
terminal. The app only connects them. It polls Linear every 2 minutes and uses no Claude tokens while idle.

## Install

You need:

- macOS 14 or later;
- the Swift command-line tools (`xcode-select --install`; full Xcode isn't needed);
- Ghostty 1.4 or later (for its AppleScript support);
- the `claude` CLI;
- the `/oncall-critical` skill in `~/.claude/skills/oncall-critical/` (not in this repo).

```zsh
cd app && ./build.zsh --install
```

This builds the app, installs it as `~/Applications/On-call Critical.app` and starts it. Run the same
command after pulling changes.

## First run

1. Click the shield in the menu bar, then **Log in with API key…**. Create a key in Linear under
   **Settings → Security & access → API keys** and paste it. The key is stored in your Keychain.
2. Allow **notifications** when macOS asks.
3. The first time you start a session, allow On-call Critical to **control Ghostty**.
4. Optional: **Settings → Launch at login**.

**Settings** also holds Refresh, Log out, About and Quit.

After a rebuild, Keychain may ask once more for the key. Choose **Always Allow**.

## Reading the menu bar

| Icon | Meaning |
|---|---|
| ⚠ 2 | 2 new tickets, not yet started |
| shield ✓ 3 | nothing new; 3 in progress |
| shield ! | logged out, or Linear can't be reached |
| Wi-Fi crossed out | offline; the menu shows the last list |

Hover the icon for a one-line count: new, in progress, waiting, done.

## Reading the menu

The menu lists Critical tickets **assigned to you** in Engineering and Product: open ones created in the
last 14 days, plus those finished in the last 7. Tickets in Duplicate, Canceled, Parked, Backlog or Future
are hidden.

| Dot | Section | Linear states |
|---|---|---|
| red | New | Triage, Todo |
| orange | In progress | In Progress, In Review |
| gray | Waiting on verification | Dev/QA Verification, handover |
| green | Done · last 7 days (submenu) | Done |

Each row shows the tenant (for example `T680`) and a short title. A **running** badge means its Claude
session is open; `⏰ 4:30 PM` means a reminder is set.

## Working a ticket

Hover a row to open its submenu:

| Item | What it does |
|---|---|
| title and `ENG-X · state · created 2d · bot looked at it` | details; "bot looked at it" means the skill has seen the ticket |
| **Start Claude session** | opens a new tab in your Ghostty window with the most tabs, in `~/drivetrain/tesseract`, and runs `claude -n ENG-X '/oncall-critical ENG-X'` |
| **Resume Claude session** | shown once you've started one; runs `claude --resume ENG-X` |
| **Go to Claude session** | shown while the session runs; jumps to its tab |
| **Open in Linear** | opens the ticket in your browser |
| **Remind me** | 30 min, 1 h, 3 h, or 9:00 tomorrow. Hold ⌥ for 5, 10 or 15 min |
| **Cancel reminder** | shown while a reminder is set |

If the skill already commented on the ticket, the session gives you a status rundown and waits. It never
comments twice.

## Notifications

A notification arrives for each new ticket, with three buttons: **Start Claude session**, **Remind me in
1 hour** and **Open in Linear**. Clicking the notification itself opens Linear.

- On the first run, the tickets already there are only recorded, so they don't all fire at once.
- Tickets the skill already handled (listed in `~/drivetrain/oncall-critical/processed.tsv`) don't notify.
- Reminders use the same notification. macOS keeps them if the app quits.
- To check notifications work, open **Settings** and hold ⌥: **Refresh** becomes **Send test notification**.

The list refreshes every 2 minutes, when you open the menu, after the Mac wakes and when the network comes
back. **Settings → Refresh** (⌘R with the menu open) does it now.

## When something's wrong

Errors show in red near the bottom of the menu. Click an error from something you did to dismiss it.

| You see | Do this |
|---|---|
| Notifications are off · turn on… | click it, then allow banners for On-call Critical |
| Allow On-call Critical to control Ghostty… | System Settings → Privacy & Security → Automation → turn on Ghostty |
| …running in a terminal this app didn't open | the session was started by hand; switch to that tab yourself |
| Linear rejected the API key | log in again with a new key |
| Keychain save failed | the key works until the app quits; try logging in again |
| Approve On-call Critical in Login Items | System Settings → General → Login Items → turn it on |

## Code

| File | What |
|---|---|
| `app/Sources/App.swift` | menu-bar item, menu, login dialog, notification buttons |
| `app/Sources/Model.swift` | ticket grouping and filters, polling, notifications, reminders, start/resume |
| `app/Sources/Linear.swift` | Linear GraphQL query, API key in Keychain |
| `app/Sources/Launcher.swift` | Ghostty AppleScript (new tab, focus) and running-session check |
| `app/build.zsh` | SwiftPM build → `.app` bundle → ad-hoc sign → install. Build number = git commit count |
| `app/Icon/make-icon.swift` | draws `icon-1024.png`. After changing it: `swift make-icon.swift icon-1024.png` |

In git history:

- the earlier launchd poller (`poll.zsh`) and SwiftBar plugin, at `265f693`;
- OAuth login, at `14b638c` (`LinearAuth` in `Linear.swift`). It was removed because only a Linear admin
  can register an OAuth app.
