# PR Queue

A macOS menu bar app that merges your GitHub PRs for you. Queue PRs, and it keeps each one up to date with its
target branch, waits for CI and approval, and squash-merges it, one PR per branch at a time.

It uses the `gh` CLI and your existing `gh` login, so every update and merge is done as you.

## Install

Needs macOS 14+, the Xcode Command Line Tools (`xcode-select --install`), and `gh` logged in (`gh auth login`).

```sh
git clone git@github.com:neeraz-dt/dt-utils.git && cd dt-utils/prqueue
scripts/make-app.sh                  # builds PR Queue.app and installs it to ~/Applications
open ~/Applications/"PR Queue.app"
```

First run:
1. Click **Allow** when macOS asks about notifications.
2. Menu bar icon → **Settings → Start at login**.

No password is needed: everything stays in your home folder.

## Use it

Click the merge-arrows icon in the menu bar. The number next to it is how many PRs are queued; it turns into ⚠
when a queued PR is paused.

**Add PRs**
- **Add PR URL from clipboard**: copy a PR link, then click.
- **Add PRs ▸**: your open PRs. Click one to add it; hover for **⧉** to copy its number. PRs already queued are ticked. Add anyone else's PR by
  its link.

**The queue** is grouped by target branch (`main-v4`, `preprod-v4`, …). Each row shows:

| Mark | Meaning |
| --- | --- |
| ● green / yellow / red / grey | Approved (or no review needed) / waiting for review / changes requested / not checked yet |
| ✓ / ✗ / 🕒 / – | Required CI passed / failed / running / unknown |
| ⚠ | Needs a look: conflict, draft, closed, error, or blocked for a reason the app can't see |
| ⏸ | Paused: the app won't act on it until the reason goes away |

- Hover a row for details: status, who approved, how long CI has run, which checks failed.
- Click the title to open the PR.
- Hover shows **⧉** to copy the PR number, **↑ ↓** to reorder within a branch and **✕** to remove.

**Merged today ▸** lists what was merged while queued, with the time.

At the bottom: who `gh` acts as and when it last checked, then **Settings ▸**, which also holds **Refresh** (⌘R),
**About** and **Quit** (⌘Q).

## How it merges

Every 60 seconds while anything is queued (or Auto-add is on), and whenever you open the menu, it checks every
queued PR on GitHub at once. Then, for each target branch, it acts on at most one PR:

1. A PR that can merge now is squash-merged.
2. Otherwise, if an approved PR is already running CI after an update, it waits for it.
3. Otherwise, it updates the next approved PR whose required CI isn't failing.

Only one PR is updated at a time per branch, because every merge makes the other PRs fall behind again; updating
them all at once would waste their CI runs.

"Required CI" means the checks the target branch requires (from its branch settings), using the latest run of
each. Failing checks that aren't required (for example the PR description checks) don't block a merge.

**Paused PRs**: closed, draft, conflict, a failed required check, or changes requested. The pause lifts by itself
once GitHub no longer shows the reason.

The merge uses `--match-head-commit`, so if someone pushes while the app is deciding, the merge is refused and
checked again.

## Settings

| Setting | What it does |
| --- | --- |
| Running | Off: keeps checking and showing status, but doesn't update or merge |
| Keep order | On: merges strictly in list order. Off (default): whichever approved PR is ready first |
| Auto-add my approved PRs | Adds your open, approved, non-draft PRs. A PR you remove with ✕ isn't added again |
| Start at login | Starts the app when you log in |
| Repo | The one repo the app works on (default `DrivetrainAi/tesseract`). Copy `owner/repo` or any URL in the repo, then click |

## Notifications

You get one when a queued PR is approved, merged, or paused, and when a PR is approved with CI passed but GitHub
still blocks the merge (sent after two checks in a row, since this shows briefly right after another merge).

## Troubleshooting

| You see | Do |
| --- | --- |
| No notifications | System Settings → Notifications → PR Queue → allow |
| ⚠ "blocked" while approved and CI passed | Open the PR. Common causes: the approval must cover the latest push (the app's update counts as a push), or an unresolved conversation |
| CI shows – and "couldn't read required checks" | GitHub didn't answer; the app won't act on that branch until it does. Usually clears on the next check |
| ⚠ "gh timed out" | A `gh` call took over 2 minutes and was stopped. Check `gh auth status` and your network |
| App doesn't start after a rebuild | Run `open ~/Applications/"PR Queue.app"` again |

## Data

`~/Library/Application Support/PRQueue/`: `queue.json` (the queue) and `merged.json` (30 days of merges). Files
are written atomically. If one can't be read, it's kept as `*.bad-<time>.json` and you get a notification; it is
never overwritten.

## Uninstall

Quit from the menu, turn off Start at login, then:

```sh
rm -rf ~/Applications/"PR Queue.app" ~/Library/Application\ Support/PRQueue
defaults delete local.prqueue
```

## Later

- **React to GitHub events instead of only polling.** `gh event listen` (preview) delivers review, merged/closed,
  push, conflict and CI-suite events for a PR within seconds; tested working for this account on 2026-11-25. It
  would let the app merge within seconds instead of within 60s. Polling would still be needed, less often, because
  no event fires when another PR merges into the target branch and ours falls behind. Costs: one long-running
  `gh` process per queued PR, subscriptions expire after 24h, events during a dropped connection are lost.

## Develop

Everything is in `Sources/App.swift`; `Sources/main.swift` only starts the app. Tests run the decision rules
and full checks (update, merge, pause, errors) against a fake `gh`:

```sh
swift test
# Command Line Tools only (no Xcode): point it at the test macros
swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

`scripts/make-app.sh` builds, bundles, signs (ad-hoc), and reinstalls the app.
