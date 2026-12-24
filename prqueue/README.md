# PR Queue

A macOS menu bar app that merges your GitHub PRs for you. Queue PRs, and it keeps each one up to date with its
target branch, waits for CI and approval, and merges it (squash by default), one PR per branch at a time.

It uses the `gh` CLI and your existing `gh` login, so every update and merge is done as you.

<p align="center">
  <img src="docs/panel-dark.png" width="380" alt="The panel in dark mode: queued PRs grouped by repo and branch">
  &nbsp;
  <img src="docs/panel-light.png" width="380" alt="The same panel in light mode">
</p>

- **Queue across repos.** PRs are grouped by repo, then target branch, each with CI, review and who approved.
- **Merges for you.** Keeps PRs up to date with their branch, waits for required CI and approval, then merges, one
  PR per branch at a time.
- **Squash, merge commit or rebase**, with a default and a per-PR switch (right-click the row).
- **Works with GitHub's merge queue** on branches that use one.
- **Drag to reorder**, or turn on Keep order for a branch to merge strictly in list order.
- **Notifications** with Open PR and Remove from queue buttons.
- **Tells you when `gh` breaks**: one banner instead of a wall of errors.

## Install

Needs macOS 14+ on Apple Silicon and Homebrew.

```sh
brew tap neeraz-dt/dt-utils https://github.com/neeraz-dt/dt-utils
brew trust neeraz-dt/dt-utils          # newer Homebrew refuses taps outside homebrew/ until trusted
brew install --cask prqueue          # also installs gh
open -a "PR Queue"
```

The app isn't notarized by Apple; the cask clears the download flag so macOS opens it anyway.

**Without Homebrew:** download `PRQueue-<version>.dmg` from the
[latest release](https://github.com/neeraz-dt/dt-utils/releases?q=prqueue), open it, and drag **PR Queue** onto
**Applications**. Install `gh` yourself (`brew install gh`, or see [cli.github.com](https://cli.github.com)). The
first time you open it, macOS says "PR Queue Not Opened" because the app isn't notarized. Click **Done**, then
open **System Settings → Privacy & Security** and click **Open Anyway** by PR Queue. Or run this once:

```sh
xattr -dr com.apple.quarantine "/Applications/PR Queue.app"
```

**Settings** opens on first run. Check three panes:
1. **Account** (top of the sidebar): shows the `gh` login, or the command to run if `gh` is missing or logged out.
2. **Repos**: switch on the repos whose PRs you want listed. It suggests the ones you've opened PRs in lately.
3. **Notifications**: click **Allow**.

Then open the panel and click **Start**. Until you do, nothing is updated or merged. After that, every PR you queue is
merged as you, without asking again, once it's approved and CI passes.

Reopen it from the panel: the gear (⌘,), or `open -a "PR Queue" --args --settings` (add a pane name, such as
`merging`, to open that pane).

**Updates**: the app checks once a day. When there's a new version, a banner appears at the top of the panel; click
**Update** to upgrade through Homebrew and relaunch.

**From source** (Intel Macs, or to hack on it): needs the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/neeraz-dt/dt-utils.git && cd dt-utils/prqueue
scripts/make-app.sh                  # builds PR Queue.app and installs it to /Applications
open -a "PR Queue"
```

## Use it

Click the merge-arrows icon in the menu bar to open the panel; click it again, press Esc, or click elsewhere to
close it. The number next to the icon is how many PRs are queued; the icon turns into ⚠ when a queued PR is paused or
`gh` stops working.

**At the top**: who `gh` acts as and when it last checked, then **Pause / Resume** (⌘P), **Refresh** (⌘R) and **Settings** (⌘,).
⌘Q quits; it asks first while PRs are queued.
A banner appears under it when something needs you. Only the most urgent one shows, in this order:

| Banner | Means |
| --- | --- |
| gh is logged out / gh isn't installed | Every `gh` call fails, so nothing updates or merges. Run the command it shows, then **Check again** |
| Ready to merge for you | New install: nothing merges until you click **Start** |
| Paused | The queue is paused (the pause button, or Running in Settings → General). The play button at the top turns it back on |
| PR Queue x.y is available | **Update** upgrades through Homebrew and relaunches |
| Finish setup | No repos picked yet |

<p align="center"><img src="docs/panel-logged-out.png" width="380" alt="The panel showing the gh is logged out banner"></p>

**Adding PRs**
- **Paste PR link**: copy a PR link, then click. Or drag a link from the browser onto the panel. A link from a repo
  that isn't in your list adds that repo too.
- **Your PRs**: your open PRs in your repos, by repo. Click **+** to queue one, and its green tick to
  take it out again. Right-click a PR to queue it with a merge method that isn't the default.
  Click a repo's name to fold it; it stays folded next time.

**The queue** is grouped by repo, then target branch (`swift-format › main`). A list icon next to the branch means
Keep order is on for it. Each row shows:

| Mark | Meaning |
| --- | --- |
| ✓ / ✗ / 🕒 / dashed circle | Required CI passed / failed / running / unknown |
| Small mark on it: ✓ / … / ✗ / ? | Approved (or no review needed) / waiting for review / changes requested / not checked yet |
| Orange text | Why it needs you. The app leaves the PR alone until that goes away |

- One line per PR: marks, title, PR number.
- Hover a row for its status, how long CI has run, who approved and which checks failed.
- Click a row to open the PR.
- **Squash / Merge / Rebase** next to the number means this PR doesn't use the default (Settings → Merging). Right-click →
  **Merge With** changes it.
- Drag a row up or down to reorder it among the PRs into the same branch.
- Hover also shows **✕** to remove. **Clear** above a list removes all of its PRs. ⌘Z undoes a removal or a clear,
  one step at a time, until you close the panel.
- Right-click a row for everything it can do: open, copy, merge method, move, remove.
- Keyboard: **↑ ↓** pick a row, **Return** opens it, **⌫** removes it, **⌘↑ ⌘↓** move it. Rows work with VoiceOver too.

**Merged today** (at the bottom) lists what was merged while queued, with the time.

## How it merges

Every 60 seconds while anything is queued (or Auto-add is on), and whenever you open the panel, it checks every
queued PR on GitHub at once. Then, for each target branch, it acts on at most one PR. (Same-named branches in two repos are separate: `main` in
repo A and `main` in repo B each get one.)

1. A PR that can merge now is merged, with its own method or the default.
2. Otherwise, if an approved PR is already running CI after an update, it waits for it.
3. Otherwise, it updates the next approved PR whose required CI isn't failing.

Only one PR is updated at a time per branch, because every merge makes the other PRs fall behind again; updating
them all at once would waste their CI runs.

"Required CI" means the checks the target branch requires (from its branch settings), using the latest run of
each. Failing checks that aren't required (for example the PR description checks) don't block a merge.
If the branch requires no checks at all, every check counts: the app waits for running ones and pauses on a failed one.

**Paused PRs**: closed, draft, conflict, a failed required check, or changes requested. The pause lifts by itself
once GitHub no longer shows the reason.

The merge uses `--match-head-commit`, so if someone pushes while the app is deciding, the merge is refused and
checked again.

**GitHub's merge queue**: on a branch that has one, the app puts the PR in GitHub's queue and keeps it listed until
GitHub merges it. If GitHub drops it, the app tells you and doesn't put it back until there's a new commit.

**When a merge fails** the app tries again on the next check, and tells you if it fails the same way twice.

## Settings

<p align="center"><img src="docs/settings-merging.png" width="700" alt="Settings, Merging pane: default merge method and Keep order per branch"></p>

| Pane | Setting | What it does |
| --- | --- | --- |
| General | Running | On: updates and merges queued PRs as you, without asking. Off: only shows their status. Remembered after a restart |
| General | Auto-add my approved PRs | Adds your open, approved, non-draft PRs. A PR you remove with ✕ isn't added again |
| General | Start at login | Starts the app when you log in |
| General | Theme | System (default) follows macOS; Light and Dark stay that way |
| General | Dark theme, Light theme | How dark or how light each theme is, 0 to 90%. Defaults: 75% and 0% |
| Merging | Default merge method | Squash (default), Merge commit or Rebase. A repo that doesn't allow it uses one it does. Change one PR by right-clicking its row |
| Merging | Keep order | Per target branch. On: merges strictly in list order. Off (default): whichever approved PR is ready first. Lists branches with PRs queued |
| Repos | Repos | The repos **Your PRs** lists |
| Notifications | Tell me when | One switch per kind: approved, merged, paused, blocked, auto-added |
| About | Check for Updates | Checks now instead of waiting for the daily check |

## Notifications

You get one when a queued PR is approved, merged, or paused, and when a PR is approved with CI passed but GitHub
still blocks the merge (sent after two checks in a row, since this shows briefly right after another merge), and
when auto-add queues one of your PRs. Switch each kind on or off in Settings → Notifications.

Click a notification to open its PR. Hover it for **Open PR** and **Remove from queue** (removed PRs aren't
auto-added again).

<p align="center"><img src="docs/settings-notifications.png" width="700" alt="Settings, Notifications pane: one switch per kind"></p>

## Troubleshooting

| You see | Do |
| --- | --- |
| No notifications | System Settings → Notifications → PR Queue → allow |
| "GitHub blocks the merge" while approved and CI passed | Open the PR. Common causes: the approval must cover the latest push (the app's update counts as a push), or an unresolved conversation |
| CI shows – and "couldn't read required checks" | GitHub didn't answer; the app won't act on that branch until it does. Usually clears on the next check |
| "gh timed out" | A `gh` call took over 2 minutes and was stopped. Check `gh auth status` and your network |
| A repo's PRs missing from Your PRs | `gh` can't read that repo (no access, or renamed). Run `gh pr list -R owner/repo` to see why |
| "Couldn't update with Homebrew" | Installed from source, not the cask: rebuild with `scripts/make-app.sh`, or switch to the cask |
| App doesn't start after a rebuild | Run `open -a "PR Queue"` again |

## Data

`~/Library/Application Support/PRQueue/`: `queue.json` (the queue) and `merged.json` (30 days of merges). Files
are written atomically. If one can't be read, it's kept as `*.bad-<time>.json` and you get a notification; it is
never overwritten.

## Uninstall

Quit from the panel (⌘Q), turn off Start at login, then `brew uninstall --zap --cask prqueue`. From source:

```sh
rm -rf /Applications/"PR Queue.app" ~/Library/Application\ Support/PRQueue
defaults delete local.prqueue
```

## Later

- **React to GitHub events instead of only polling.** `gh event listen` (preview) delivers review, merged/closed,
  push, conflict and CI-suite events for a PR within seconds; tested working for this account on 2026-11-25. It
  would let the app merge within seconds instead of within 60s. Polling would still be needed, less often, because
  no event fires when another PR merges into the target branch and ours falls behind. Costs: one long-running
  `gh` process per queued PR, subscriptions expire after 24h, events during a dropped connection are lost.

## Develop

`Sources/App.swift` has the queue and the menu bar icon, `Sources/Panel.swift` the panel under it,
`Sources/Settings.swift` the Settings window; `Sources/main.swift` only
starts the app. Tests run the decision rules
and full checks (update, merge, pause, errors) against a fake `gh`:

```sh
swift test
# Command Line Tools only (no Xcode): point it at the test macros
swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

`scripts/make-app.sh` builds, bundles, signs (ad-hoc), and reinstalls the app.

To try changes on a throwaway queue, with nothing merged:
`open --env PRQUEUE_DIR=/tmp/prq /Applications/"PR Queue.app" --args --paused --panel`. `PRQUEUE_DIR` keeps the
queue and settings apart from your real ones, `--paused` starts with Running off, and `--panel` opens the panel.
Add `--env GH_TOKEN=bad` to see the logged-out banner. The screenshots in `docs/` were made this way, with open PRs
from public Swift repos.

**Release**: bump `CFBundleShortVersionString` and `CFBundleVersion` in `App/Info.plist`, commit to `main`, then
`scripts/release.sh "what changed"`. It uploads the build as GitHub release `prqueue-v<version>` in the repo named by
`PRQReleasesRepo` (Info.plist), then updates and pushes `Casks/prqueue.rb`. Builds are Apple Silicon only (a
two-arch build needs full Xcode).

## License

MIT. See [LICENSE](../LICENSE).
