# PR Queue

macOS menu bar app that keeps queued GitHub PRs up to date with their target branch and squash-merges them,
one PR per branch at a time. Uses the `gh` CLI and your existing `gh` login.

- Approval dot: green approved, yellow waiting, red changes requested.
- CI mark (required checks of the target branch only): ✓ passed, ✗ failed, clock running.
- ⚠: conflict, draft, closed, error, or blocked for an unknown reason (hover for details).
- Any order (default): merges whichever approved PR is ready. "Keep order": merges in list order.
- Checks every 60s while anything is queued, and whenever you open the menu.

## Build and install

```sh
scripts/make-app.sh                       # builds PR Queue.app, installs to ~/Applications
open ~/Applications/"PR Queue.app"
```

Allow notifications for PR Queue when macOS asks. Add the app to Login Items to start it at login.

Self-test: `swift build && .build/debug/PRQueue --selftest`

Needs macOS 14+, the Xcode Command Line Tools, and `gh auth login`.
