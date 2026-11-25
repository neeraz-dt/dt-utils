# oncall-critical

Every 15 minutes, launchd runs `poll.zsh`. It checks Linear for **Critical** tickets that are assigned
to me and were created in the last 7 days. For each new one, it shows a macOS dialog:

- **Start** opens a new tab in the Ghostty window that has the most tabs (a new window if none is
  open) and runs `claude -n ENG-X '/oncall-critical ENG-X'`. Resume later with `claude --resume ENG-X`.
- **Later** asks again on the next run. Leaving the dialog alone for 10 minutes also counts as Later.
- **Skip** never asks about that ticket again.

Nothing starts without a click. Polling uses no Claude tokens.

## Needs

- macOS, zsh, `curl`, `jq`, Ghostty 1.4+ (for AppleScript support), and the `claude` CLI.
- `LINEAR_API_KEY` exported in `~/.dtsecrets`.
- The `/oncall-critical` Claude skill in `~/.claude/skills/oncall-critical/`. It is not in this repo.
- This repo cloned to `~/drivetrain/oncall-critical`. The script reads and writes its state there.

## Install the launchd job

```zsh
cat > ~/Library/LaunchAgents/ai.drivetrain.oncall-critical.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>ai.drivetrain.oncall-critical</string>
  <key>ProgramArguments</key>
  <array><string>/bin/zsh</string><string>$HOME/drivetrain/oncall-critical/poll.zsh</string></array>
  <key>StartInterval</key><integer>900</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$HOME/drivetrain/oncall-critical/launchd.out</string>
  <key>StandardErrorPath</key><string>$HOME/drivetrain/oncall-critical/launchd.out</string>
</dict>
</plist>
EOF
plutil -lint ~/Library/LaunchAgents/ai.drivetrain.oncall-critical.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/ai.drivetrain.oncall-critical.plist
```

launchd does not expand `~` or `$HOME`, so the heredoc writes in the full path.

The first time you click Start, macOS asks whether the poller may control Ghostty. Allow it, or no tab
will open.

## Check and test

```zsh
./poll.zsh --list      # what Linear returns and which tickets are new; no dialog
./poll.zsh --dry-run   # real tickets, all treated as new; shows the dialogs, opens and records nothing
tail poll.log          # one line per run
launchctl print gui/$(id -u)/ai.drivetrain.oncall-critical | grep -E 'state|last exit'
```

Edits to `poll.zsh` apply on the next run. There is nothing to reload.

## Turn off

```zsh
launchctl bootout gui/$(id -u)/ai.drivetrain.oncall-critical
rm ~/Library/LaunchAgents/ai.drivetrain.oncall-critical.plist
```

## Local files (gitignored)

| File | Written by | Holds |
|---|---|---|
| `asked.tsv` | `poll.zsh` | Start/Skip answers: `ID  start\|skip  UTC` |
| `processed.tsv` | the `/oncall-critical` skill | tickets it already handled. The poller never asks about these again |
| `log.md` | the `/oncall-critical` skill | the full triage and comment for each ticket |
| `poll.log` | `poll.zsh` | one line per run, the last 500 kept |
| `launchd.out` | launchd | stray output |
