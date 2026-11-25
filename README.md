# oncall-critical

A macOS menu-bar app that connects my Linear tickets labelled **Critical** to Claude sessions. It
shows where each ticket stands, sends a notification for each new one, and starts or resumes a
Claude session named after the ticket in Ghostty. Linear owns the tickets, the `/oncall-critical`
skill owns triage, and Ghostty owns the terminal. The app only connects them, and uses no Claude
tokens while idle.

## What it shows

The menu-bar icon shows **⚠ N** when N tickets are new (not yet started). When nothing is new, it shows a
shield with the number in progress. A shield with **!** means logged out or Linear can't be reached; a
crossed-out Wi-Fi icon means offline.

The menu lists tickets labelled Critical and **assigned to me** in Engineering and Product: open ones
created in the last 14 days, plus those completed in the last 7. Duplicate, Canceled, Parked, Backlog and
Future states are hidden.

| Dot | State |
|---|---|
| red | new (Triage, Todo) |
| orange | in progress (In Progress, In Review) |
| gray | waiting (Dev/QA Verification, handover) |
| green | done in the last 7 days (submenu) |

Each row shows the dot, the **tenant** and a short title, plus a **running** badge while its Claude session
is live. Hover a row for its submenu:

- the full title, and `ENG-X · state · age · bot looked at it` (the skill's `tess-oncall-bot` label);
- **Start / Resume / Go to Claude session**:
  - **Start** opens a new tab in the Ghostty window that has the most tabs, in `~/drivetrain/tesseract`,
    running `claude -n ENG-X '/oncall-critical ENG-X'`;
  - **Resume** runs `claude --resume ENG-X`;
  - **Go to** jumps to the tab where that session is already running. This only works for tabs the app
    opened; a session started by hand shows an error instead;
- **Open in Linear**.
- **Remind me** (in 30 min, 1 h or 3 h, or 9:00 tomorrow — always the next day) schedules a notification for that ticket. Hold ⌥ for
  short ones: 5, 10 or 15 min.
  The row shows `⏰ 4:30 PM` until it fires; **Cancel reminder** removes it. macOS keeps reminders across app
  restarts.

If the skill already commented on a ticket, `/oncall-critical ENG-X` gives a status rundown and waits.
It never comments twice.

A **notification** arrives for each new Critical ticket, with **Start Claude session**, **Remind me in 1
hour** and **Open in Linear** buttons. The first run only records the tickets already there, so they don't
all fire at once. Tickets the skill already handled (`~/drivetrain/oncall-critical/processed.tsv`) are
skipped. To send a test notification, hold ⌥
while the menu is open; Refresh changes to **Send test notification**.

The app refreshes every 2 minutes, when the menu opens, after the Mac wakes, and when the network
comes back.

## Build and install

You need macOS 14 or later and the Swift command-line tools (`xcode-select --install`); full Xcode isn't
needed. You also need Ghostty 1.4+ (for AppleScript support), the `claude` CLI, and the
`/oncall-critical` skill in `~/.claude/skills/oncall-critical/`. The skill is not in this repo.

```zsh
cd app && ./build.zsh --install    # builds, ad-hoc signs, installs ~/Applications/On-call Critical.app, relaunches
```

Then, from the menu:

- **Log in with API key…:** Linear → Settings → Security & access → API keys. The key is stored in your
  Keychain.
- **Log in with Linear (OAuth)…:** a Linear admin first registers an OAuth app with the callback URL
  `http://localhost:53682/callback`. It uses PKCE, so there is no client secret.
- **Launch at login**, if you want it.

macOS asks once each for **notifications** and for **controlling Ghostty**. Allow both. Each rebuild is a
newly signed app, so Keychain may ask once more. Choose **Always Allow**.

## Code

| File | What |
|---|---|
| `app/Sources/App.swift` | Menu-bar item, native menu, login dialogs, notification buttons |
| `app/Sources/Model.swift` | Ticket grouping and filters, polling, notifications, reminders, start/resume |
| `app/Sources/Linear.swift` | Linear GraphQL query, OAuth (PKCE + local redirect), Keychain |
| `app/Sources/Launcher.swift` | Ghostty AppleScript (new tab, focus) and running-session detection |
| `app/build.zsh` | SwiftPM build → `.app` bundle (icon; build number = git commit count) → ad-hoc sign → install |
| `app/Icon/make-icon.swift` | Draws `icon-1024.png` (beacon on red). Rerun after changing the design: `swift make-icon.swift icon-1024.png` |

The earlier launchd poller (`poll.zsh`) and SwiftBar plugin are in git history (`265f693`).
