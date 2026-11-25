# PR Queue

macOS menu bar app that keeps queued GitHub PRs up to date with their target branch and squash-merges them,
one PR per branch at a time. Uses the `gh` CLI and your existing `gh` login, so merges show as you.

- Works on one repo (default `DrivetrainAi/tesseract`). Change it in Settings: copy `owner/repo` or any URL
  in the repo, then click "Repo:".
- Add PRs from the clipboard or from "Add PRs" (yours first, others grouped by engineer), one at a time.
- Approval dot: green approved or no review needed, yellow waiting, red changes requested, grey not checked yet.
- CI mark (latest run of the branch's required checks, or all checks if none are required):
  ✓ passed, ✗ failed, clock running, – unknown.
- ⚠: conflict, draft, closed, error, or blocked for an unknown reason. Hover a row for details.
- Any order (default): merges whichever approved PR is ready. Settings → Keep order: merges in list order.
- Checks every 60s while anything is queued (or Auto-add is on), and whenever you open the menu.
- Notifies on approval, merge, pause, and "approved, CI passed, but merge is blocked".
- Merged today lists what was merged while queued (kept 30 days).

Data: `~/Library/Application Support/PRQueue/queue.json` and `merged.json`, written atomically. An unreadable
file is kept aside as `*.bad-<time>.json`, never overwritten.

## Build and install

```sh
scripts/make-app.sh                       # builds PR Queue.app, installs to ~/Applications
open ~/Applications/"PR Queue.app"
```

Allow notifications for PR Queue when macOS asks. Turn on Settings → Start at login.

Self-test: `swift build && .build/debug/PRQueue --selftest`

Needs macOS 14+, the Xcode Command Line Tools, and `gh auth login`.
