import Foundation
import Testing
@testable import PRQueue

// Full checks (Queue.tick) against a fake gh: what gets updated, merged, paused, and what is left alone.

func url(_ n: Int, _ repo: String = "o/r") -> String { "https://github.com/\(repo)/pull/\(n)" }
let buildOK = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil, name: "Build")
let buildRunning = PRInfo.Check(status: "IN_PROGRESS", conclusion: nil, state: nil, name: "Build")
let buildFailed = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil, name: "Build")
let lintFailed = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil, name: "Lint")

struct GHError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

// GitHub as gh sees it. Branches "main" and "pre" require the "Build" check.
@MainActor final class FakeGitHub {
    var prs: [String: PRInfo] = [:]
    var required: [String: [String]] = ["main": ["Build"], "pre": ["Build"]]   // no entry: lookup fails
    var mine = "[]"                // gh pr list --author @me
    var did: [String] = []         // "update 1", "merge 1"
    var notes: [String] = []
    var mergeError: String?        // gh pr merge fails with this
    var onMerge: () -> Void = {}
    var viewError: String?         // gh pr view fails with this
    var onView: () -> Void = {}
    var mergeQueue = Queue.MergeQueue()
    var allowed = [true, true, true]   // squash, merge commit, rebase

    func pr(_ n: Int, _ mergeState: String, base: String = "main", state: String = "OPEN",
            review: String? = "APPROVED", checks: [PRInfo.Check] = [buildOK], repo: String = "o/r") {
        prs[url(n, repo)] = PRInfo(number: n, title: "PR \(n)", state: state, isDraft: false, baseRefName: base,
                             headRefOid: "sha\(n)", mergeStateStatus: mergeState, statusCheckRollup: checks,
                             reviewDecision: review)
    }

    func run(_ a: [String]) throws -> Data {
        let n = a.count > 2 ? String(a[2].split(separator: "/").last ?? "") : ""
        switch (a[0], a[1]) {
        case ("pr", "view"):
            onView()
            guard let p = prs[a[2]] else { throw GHError(viewError ?? "no such PR") }
            return try JSONEncoder().encode(p)
        case ("pr", "list"): return Data((a[3] == "o/r" ? mine : "[]").utf8)   // -R <repo>
        case ("pr", "update-branch"):
            did.append("update \(n)")
            prs[a[2]]!.mergeStateStatus = "BLOCKED"; prs[a[2]]!.statusCheckRollup = [buildRunning]
        case ("pr", "merge"):
            // Only the commit we looked at.
            #expect(Array(a.suffix(2)) == ["--match-head-commit", prs[a[2]]!.headRefOid])
            did.append(a[3] == "--squash" ? "merge \(n)" : "merge \(n) \(a[3])"); onMerge()
            if let e = mergeError { throw GHError(e) }
            if mergeQueue.isMergeQueueEnabled { mergeQueue.isInMergeQueue = true } else { prs[a[2]]!.state = "MERGED" }
        case ("api", "graphql") where viewError != nil: throw GHError(viewError!)
        case ("api", "graphql") where a[3].hasPrefix("u="): return try JSONEncoder().encode(mergeQueue)
        case ("api", "graphql"):
            return Data(#"{"squashMergeAllowed":\#(allowed[0]),"mergeCommitAllowed":\#(allowed[1]),"rebaseMergeAllowed":\#(allowed[2])}"#.utf8)
        case ("api", "user"): return Data("me\n".utf8)
        case ("api", let path):   // repos/o/r/branches/B or repos/o/r/rules/branches/B
            guard let names = required[String(path.split(separator: "/").last!)] else { throw GHError("HTTP 502") }
            return Data((path.contains("/rules/") ? "" : names.joined(separator: "\n")).utf8)
        default: Issue.record("unexpected gh \(a)")
        }
        return Data()
    }
}

@MainActor func makeQueue(_ gh: FakeGitHub, _ ns: Int..., dir: URL? = nil) async -> Queue {
    let d = UserDefaults(suiteName: "PRQueueTests")!
    d.removePersistentDomain(forName: "PRQueueTests")
    d.set(["o/r"], forKey: "repos")
    let q = Queue(dir: dir ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                  defaults: d, gh: { try await gh.run($0) },
                  notify: { n in MainActor.assumeIsolated { gh.notes.append(n.text) } })
    for n in ns { await q.add(url(n), check: false) }
    return q
}

extension Queue {
    var queued: [String] { entries.map(\.title) }
    func entry(_ n: Int) -> Entry? { entries.first { $0.url == url(n) } }
}

@MainActor @Suite(.serialized) struct Tick {
    let gh = FakeGitHub()

    @Test func mergesReadyPR() async {
        gh.pr(1, "CLEAN")
        let q = await makeQueue(gh, 1)
        await q.tick()
        #expect(gh.did == ["merge 1"])
        #expect(q.entries.isEmpty)
        #expect(q.merged.map(\.url) == [url(1)] && q.merged[0].byApp)
        #expect(gh.notes == ["Merged #1 PR 1"])   // no "Approved": it already was when added
    }

    // BEHIND → update → wait for CI → merge.
    @Test func updateThenMerge() async {
        gh.pr(1, "BEHIND")
        let q = await makeQueue(gh, 1)
        await q.tick()
        #expect(gh.did == ["update 1"])
        #expect(q.entry(1)?.status.hasPrefix("updating") == true)
        await q.tick()
        #expect(gh.did == ["update 1"])
        #expect(q.entry(1)?.status == "CI running")
        gh.pr(1, "CLEAN")
        await q.tick()
        #expect(gh.did == ["update 1", "merge 1"])
    }

    @Test func onePRPerBranchPerCheck() async {
        gh.pr(1, "CLEAN"); gh.pr(2, "CLEAN"); gh.pr(3, "CLEAN", base: "pre")
        let q = await makeQueue(gh, 1, 2, 3)
        await q.tick()
        #expect(gh.did.sorted() == ["merge 1", "merge 3"])
        #expect(q.queued == ["#2 PR 2"])
        await q.tick()
        #expect(gh.did.sorted() == ["merge 1", "merge 2", "merge 3"])
    }

    @Test func mergeBeatsUpdate() async {
        gh.pr(1, "BEHIND"); gh.pr(2, "CLEAN")
        let q = await makeQueue(gh, 1, 2)
        await q.tick()
        #expect(gh.did == ["merge 2"])
    }

    @Test func unapprovedDoesNotHoldUpApproved() async {
        gh.pr(1, "BEHIND", review: "REVIEW_REQUIRED"); gh.pr(2, "BEHIND")
        let q = await makeQueue(gh, 1, 2)
        await q.tick()
        #expect(gh.did == ["update 2"])
    }

    @Test func noReviewRequiredCountsAsApproved() async {
        gh.pr(1, "BEHIND", review: nil)
        let q = await makeQueue(gh, 1)
        await q.tick()
        #expect(gh.did == ["update 1"])
    }

    @Test func keepOrderWaitsForFirst() async {
        gh.pr(1, "BLOCKED", review: "REVIEW_REQUIRED"); gh.pr(2, "CLEAN")
        let q = await makeQueue(gh, 1, 2)
        q.keepOrder = ["o/r|main"]
        await q.tick()
        #expect(gh.did.isEmpty)
        #expect(q.entry(1)?.status == "review: waiting for approval")
    }

    // An approved PR running CI is in flight: don't update a second one.
    @Test func oneUpdateInFlight() async {
        gh.pr(1, "BLOCKED", checks: [buildRunning]); gh.pr(2, "BEHIND")
        let q = await makeQueue(gh, 1, 2)
        await q.tick()
        #expect(gh.did.isEmpty)
    }

    @Test func noUpdateWhenRequiredCIFailed() async {
        gh.pr(1, "BEHIND", checks: [buildFailed])
        let q = await makeQueue(gh, 1)
        await q.tick()
        #expect(gh.did.isEmpty)
        #expect(q.entry(1)?.ci == "fail")
    }

    @Test func nonRequiredFailureStillMerges() async {
        gh.pr(1, "UNSTABLE", checks: [buildOK, lintFailed])
        let q = await makeQueue(gh, 1)
        await q.tick()
        #expect(gh.did == ["merge 1"])
    }

    @Test func pausesThenResumes() async {
        gh.pr(1, "DIRTY")
        let q = await makeQueue(gh, 1)
        await q.tick()
        #expect(gh.did.isEmpty)
        #expect(q.entry(1)?.paused == true && q.entry(1)?.status == "conflict")
        #expect(gh.notes == ["Paused #1 PR 1: conflict"])
        await q.tick()
        #expect(gh.notes.count == 1)   // told once
        gh.pr(1, "CLEAN")   // conflict fixed: unpaused and merged in the same check
        await q.tick()
        #expect(gh.did == ["merge 1"])
    }

    @Test(arguments: [
        ("BLOCKED", "OPEN", "APPROVED", [buildFailed], "blocked: a required check failed"),
        ("BLOCKED", "OPEN", "CHANGES_REQUESTED", [buildOK], "blocked: changes requested"),
        ("CLEAN", "CLOSED", "APPROVED", [buildOK], "closed"),
    ])
    func pauses(merge: String, state: String, review: String, checks: [PRInfo.Check], why: String) async {
        gh.pr(1, merge, state: state, review: review, checks: checks); gh.pr(2, "BEHIND")
        let q = await makeQueue(gh, 1, 2)
        await q.tick()
        #expect(q.entry(1)?.paused == true && q.entry(1)?.status == why)
        #expect(gh.did == ["update 2"])   // a paused PR doesn't block the branch
    }

    @Test func mergedOnGitHub() async {
        gh.pr(1, "CLEAN")
        let q = await makeQueue(gh, 1)
        gh.prs[url(1)]!.state = "MERGED"
        await q.tick()
        #expect(gh.did.isEmpty && q.entries.isEmpty)
        #expect(q.merged.count == 1 && !q.merged[0].byApp)
    }

    // Without the required checks we can't tell pass from fail: no update, merge or pause on that branch.
    @Test func requiredChecksUnreadable() async {
        gh.pr(1, "CLEAN"); gh.pr(2, "DIRTY"); gh.pr(3, "CLEAN", base: "pre")
        let q = await makeQueue(gh, 1, 2, 3)
        gh.required["main"] = nil
        await q.tick()
        #expect(gh.did == ["merge 3"])
        #expect(q.entry(1)?.status == "error: couldn't read required checks for main")
        #expect(q.entry(1)?.ci == "unknown")
        #expect(q.entry(2)?.paused == false)
    }

    @Test func runningOffOnlyRefreshes() async {
        gh.pr(1, "CLEAN"); gh.pr(2, "DIRTY")
        let q = await makeQueue(gh, 1, 2)
        q.running = false
        await q.tick()
        #expect(gh.did.isEmpty)
        #expect(q.entry(1)?.ci == "pass")
        #expect(q.entry(2)?.paused == false)
    }

    // e.g. someone pushed after we looked (--match-head-commit refuses). Kept, retried next check.
    @Test func failedMergeRetries() async {
        gh.pr(1, "CLEAN")
        let q = await makeQueue(gh, 1)
        gh.mergeError = "Head branch was modified"
        await q.tick()
        #expect(q.entry(1)?.status == "error: Head branch was modified")
        #expect(q.merged.isEmpty)
        gh.mergeError = nil
        await q.tick()
        #expect(gh.did == ["merge 1", "merge 1"] && q.entries.isEmpty)
    }

    @Test func viewFailureDoesNotBlockBranch() async {
        gh.pr(1, "CLEAN"); gh.pr(2, "CLEAN")
        let q = await makeQueue(gh, 1, 2)
        gh.prs[url(1)] = nil
        await q.tick()
        #expect(q.entry(1)?.status == "error: gh pr view failed")
        #expect(gh.did == ["merge 2"])
    }

    // Running turned off while another branch's merge was in progress: the second branch isn't touched.
    @Test func runningOffMidCheck() async {
        gh.pr(1, "CLEAN"); gh.pr(2, "CLEAN", base: "pre")
        let q = await makeQueue(gh, 1, 2)
        gh.onMerge = { q.running = false }
        await q.tick()
        #expect(gh.did.count == 1)
    }

    @Test func targetBranchFollowsGitHub() async {
        gh.pr(1, "BLOCKED", checks: [buildRunning])
        let q = await makeQueue(gh, 1)
        gh.prs[url(1)]!.baseRefName = "pre"
        await q.tick()
        #expect(q.entry(1)?.base == "pre")
    }

    // Approved, CI passed, still blocked: told once, and only on the second check in a row.
    @Test func stuckNotifiesOnce() async {
        gh.pr(1, "BLOCKED")
        let q = await makeQueue(gh, 1)
        await q.tick()
        #expect(gh.notes.isEmpty)
        await q.tick(); await q.tick()
        #expect(gh.notes == ["Approved and CI passed, but merge is blocked: #1 PR 1"])
    }

    @Test func notifiesNewApproval() async {
        gh.pr(1, "BLOCKED", review: "REVIEW_REQUIRED")
        let q = await makeQueue(gh, 1)
        await q.tick()
        gh.pr(1, "BLOCKED", checks: [buildRunning])
        await q.tick()
        #expect(gh.notes == ["Approved: #1 PR 1"])
    }

    // A kind switched off in Settings sends nothing.
    @Test func mutedApprovalIsSilent() async {
        gh.pr(1, "BLOCKED", review: "REVIEW_REQUIRED")
        let q = await makeQueue(gh, 1)
        q.mutedNotes = ["approved"]
        await q.tick()
        gh.pr(1, "BLOCKED", checks: [buildRunning])
        await q.tick()
        #expect(gh.notes.isEmpty)
    }

    // A PR from a repo not in the list is added, and so is its repo. Duplicates and junk are not.
    @Test func addOtherRepoAndRejectDuplicates() async {
        gh.pr(1, "CLEAN"); gh.pr(2, "CLEAN", repo: "x/y")
        let q = await makeQueue(gh, 1, 1)
        await q.add(url(2, "x/y"), check: false)
        await q.add("not a link", check: false)
        #expect(q.queued == ["#1 PR 1", "#2 PR 2"])
        #expect(q.repos == ["o/r", "x/y"])
        #expect(gh.notes == ["Not a PR link: not a link"])
    }

    // `main` in two repos are separate merge lines: one merge each in the same check.
    @Test func sameBranchInTwoRepos() async {
        gh.pr(1, "CLEAN"); gh.pr(2, "CLEAN"); gh.pr(3, "CLEAN", repo: "x/y")
        let q = await makeQueue(gh, 1, 2)
        await q.add(url(3, "x/y"), check: false)
        await q.tick()
        #expect(gh.did.sorted() == ["merge 1", "merge 3"])
        #expect(moved(q.entries, url(2), onto: url(3, "x/y")).map(\.url) == q.entries.map(\.url))   // other repo's line
    }

    // Default squash; a PR can flip to a merge commit, and flipping back follows the default again.
    @Test func mergeMethodPerPR() async {
        gh.pr(1, "CLEAN"); gh.pr(2, "CLEAN", base: "pre"); gh.pr(3, "CLEAN", base: "x")
        gh.required["x"] = ["Build"]
        let q = await makeQueue(gh, 1, 2, 3)
        q.setMethod(q.entry(2)!, .merge)
        q.setMethod(q.entry(3)!, .merge); q.setMethod(q.entry(3)!, .squash)   // and back
        #expect(q.entry(2)?.mergeMethod == .merge && q.entry(3)?.mergeMethod == nil)
        await q.tick()
        #expect(gh.did.sorted() == ["merge 1", "merge 2 --merge", "merge 3"])
    }

    // Keep order is per branch: on for main only, so pre merges whichever is ready.
    @Test func keepOrderPerBranch() async {
        gh.pr(1, "BLOCKED", review: "REVIEW_REQUIRED"); gh.pr(2, "CLEAN")
        gh.pr(3, "BLOCKED", base: "pre", review: "REVIEW_REQUIRED"); gh.pr(4, "CLEAN", base: "pre")
        let q = await makeQueue(gh, 1, 2, 3, 4)
        q.keepOrder = ["o/r|main"]
        await q.tick()
        #expect(gh.did == ["merge 4"])
    }

    // The old one-switch Keep order turns on every branch queued at upgrade.
    @Test func oldKeepOrderCarriesOver() async {
        gh.pr(1, "BLOCKED"); gh.pr(2, "BLOCKED", base: "pre")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _ = await makeQueue(gh, 1, 2, dir: dir)
        let d = UserDefaults(suiteName: "PRQueueTests")!
        d.removePersistentDomain(forName: "PRQueueTests")
        d.set(true, forKey: "keepOrder")
        let q = Queue(dir: dir, defaults: d, gh: { _ in Data() }, notify: { _ in })
        #expect(q.keepOrder == ["o/r|main", "o/r|pre"])
    }

    // Logged out: one problem for the whole app, cleared by the next call that works.
    @Test func ghLoggedOut() async {
        gh.pr(1, "BLOCKED")
        let q = await makeQueue(gh, 1)
        let saved = gh.prs; gh.prs = [:]
        gh.viewError = "To get started with GitHub CLI, please run:  gh auth login"
        await q.tick()
        #expect(q.ghProblem == "gh is logged out")
        gh.prs = saved; gh.viewError = nil
        await q.tick()
        #expect(q.ghProblem == nil)
    }

    // Older builds kept one repo under "repo".
    @Test func oldSingleRepoSettingCarriesOver() {
        let d = UserDefaults(suiteName: "PRQueueTests")!
        d.removePersistentDomain(forName: "PRQueueTests")
        d.set("a/b", forKey: "repo")
        let q = Queue(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                      defaults: d, gh: { _ in Data() }, notify: { _ in })
        #expect(q.repos == ["a/b"])
    }

    // Never set a repo (used the old default): take the repos of PRs already queued.
    @Test func reposFromQueuedPRs() async {
        gh.pr(1, "BLOCKED")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _ = await makeQueue(gh, 1, dir: dir)
        let d = UserDefaults(suiteName: "PRQueueTests")!
        d.removePersistentDomain(forName: "PRQueueTests")
        let q = Queue(dir: dir, defaults: d, gh: { _ in Data() }, notify: { _ in })
        #expect(q.repos == ["o/r"])
    }

    @Test func queueSurvivesRestart() async {
        gh.pr(1, "BLOCKED"); gh.pr(2, "BLOCKED")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _ = await makeQueue(gh, 2, 1, dir: dir)
        let again = await makeQueue(gh, dir: dir)
        #expect(again.queued == ["#2 PR 2", "#1 PR 1"])
    }

    // + in Your PRs, clicked while a check is running: shown at once, no error mark, and checked right after.
    @Test func addFromListDuringCheck() async throws {
        gh.pr(1, "BLOCKED"); gh.pr(2, "CLEAN")
        let q = await makeQueue(gh, 1)
        let ref = try JSONDecoder().decode(PRRef.self, from: Data(
            #"{"url":"\#(url(2))","number":2,"title":"PR 2","isDraft":false,"baseRefName":"main","reviewDecision":"APPROVED"}"#.utf8))
        var seen: [String] = []
        q.onChange = { if let s = q.entry(2)?.status { seen.append(s) } }
        gh.onView = { [gh] in
            gh.onView = {}
            Task { await q.add(ref); await q.add(ref) }   // twice: still one row
        }
        await q.tick()
        #expect(seen.first == "queued" && !seen.contains { $0.hasPrefix("error") })
        #expect(gh.did == ["merge 2"])
        #expect(q.queued == ["#1 PR 1"])
    }

    // GitHub's own merge queue: `gh pr merge` only puts the PR in line, so it stays listed until it's really merged.
    @Test func githubMergeQueue() async {
        gh.pr(1, "CLEAN"); gh.mergeQueue.isMergeQueueEnabled = true
        let q = await makeQueue(gh, 1)
        await q.tick(); await q.tick()
        #expect(gh.did == ["merge 1"] && q.merged.isEmpty)
        #expect(q.entry(1)?.status == "in GitHub's merge queue")
        gh.prs[url(1)]!.state = "MERGED"
        await q.tick()
        #expect(q.entries.isEmpty && q.merged.first?.byApp == true)
    }

    // Dropped from it: not put back until there's a new commit, and told once.
    @Test func githubMergeQueueDrops() async {
        gh.pr(1, "CLEAN"); gh.mergeQueue.isMergeQueueEnabled = true
        let q = await makeQueue(gh, 1)
        await q.tick()
        gh.mergeQueue.isInMergeQueue = false
        await q.tick(); await q.tick(); await q.tick()
        #expect(gh.did == ["merge 1"])
        #expect(gh.notes.filter { $0.contains("dropped") }.count == 1)
        gh.prs[url(1)]!.headRefOid = "fixed"
        await q.tick()
        #expect(gh.did == ["merge 1", "merge 1"])
    }

    // The default is squash; a repo without it uses what it does allow, and only that is offered.
    @Test func methodRepoAllows() async {
        gh.pr(1, "BLOCKED"); gh.allowed = [false, false, true]
        let q = await makeQueue(gh, 1)
        await q.tick()
        #expect(q.allowedMethods(q.entry(1)!.repo) == [.rebase] && q.method(q.entry(1)!) == .rebase)
        gh.pr(1, "CLEAN")
        await q.tick()
        #expect(gh.did == ["merge 1 --rebase"])
    }

    @Test func tellsOnceWhenMergeKeepsFailing() async {
        gh.pr(1, "CLEAN"); gh.mergeError = "no permission"
        let q = await makeQueue(gh, 1)
        await q.tick()
        #expect(gh.notes.isEmpty)   // could be brief
        await q.tick(); await q.tick()
        #expect(gh.notes == ["Can't merge #1 PR 1: no permission"])
    }

    // New install: nothing merges until Start. Turning Running off is remembered; older builds' users keep running.
    @Test func runningSurvivesRestart() async {
        gh.pr(1, "CLEAN")
        let name = UUID().uuidString, d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        func launch() -> Queue { Queue(dir: dir, defaults: d, gh: { [gh] in try await gh.run($0) }, notify: { _ in }) }
        var q = launch()
        await q.add(url(1))
        #expect(!q.running && !q.started && gh.did.isEmpty)
        q = launch()   // has a repo and a PR now, but Start was never pressed
        #expect(!q.running && !q.started)
        q.running = true; q.running = false
        q = launch()
        #expect(!q.running && q.started)
        d.removeObject(forKey: "running"); d.removeObject(forKey: "started")
        #expect(launch().running)
    }

    // Clear empties one queue only, and one undo puts it all back where it was.
    @Test func clearQueue() async {
        for n in 1...5 { gh.pr(n, "BLOCKED", base: n % 2 == 0 ? "pre" : "main") }
        let q = await makeQueue(gh, 1, 2, 3, 4, 5)
        await q.tick()
        let before = q.queued
        q.dismiss(q.groups.first { $0.items[0].base == "main" }!.items)
        #expect(q.entries.map(\.base) == ["pre", "pre"] && q.notice?.text == "Removed 3 PRs from main")
        q.undoRemove()
        #expect(q.queued == before)
        q.dismiss(q.entries.filter { $0.base == "main" })
        await q.add(url(3), check: false)   // one added back by hand: undo returns the other two, once
        q.undoRemove()
        #expect(q.queued.sorted() == before)
    }

    @Test func undoRemove() async {
        gh.pr(1, "BLOCKED"); gh.pr(2, "BLOCKED"); gh.pr(3, "BLOCKED")
        let q = await makeQueue(gh, 1, 2, 3)
        q.dismiss(q.entry(2)!)
        #expect(q.queued == ["#1 PR 1", "#3 PR 3"])
        q.dismiss(q.entry(1)!)
        q.undoRemove(); q.undoRemove(); q.undoRemove()   // both come back; a third does nothing
        #expect(q.queued == ["#1 PR 1", "#2 PR 2", "#3 PR 3"] && q.notice == nil)
        q.dismiss(q.entry(2)!); q.forgetRemoved(); q.undoRemove()   // panel closed in between
        #expect(q.queued == ["#1 PR 1", "#3 PR 3"])
        q.dismiss(q.entry(1)!)
        await q.add(url(1), check: false)   // added back by hand: nothing left to undo
        #expect(q.notice == nil && q.queued == ["#3 PR 3", "#1 PR 1"])
    }

    // Any page of a PR is that PR; a second paste says so instead of adding it twice.
    @Test func samePRFromAnotherPage() async {
        gh.pr(1, "BLOCKED")
        let q = await makeQueue(gh, 1)
        await q.add(url(1) + "/files?w=1#diff", check: false)
        #expect(q.queued == ["#1 PR 1"] && q.adding.isEmpty)
        #expect(q.notice?.text == "Already queued: #1 PR 1")
        #expect(prLink("https://github.com/o/r/issues/1") == nil && prLink("https://github.com/o/r") == nil)
    }

    @Test func reasons() {
        func r(_ status: String, stuck: Bool? = nil, failed: [String]? = nil) -> String? {
            reason(Entry(url: url(1), base: "main", title: "", status: status, stuckNotified: stuck, failedChecks: failed))
        }
        #expect(r("queued") == nil && r("CI running") == nil && r("review: waiting for approval") == nil)
        #expect(r("conflict") == "Conflicts with main")
        #expect(r("blocked: a required check failed", failed: ["Build", "Lint (not required)"]) == "Failed: Build")
        #expect(r("error: no permission") == "No permission")
        #expect(r("blocked: unknown reason, check GitHub") == nil)
        #expect(r("blocked: unknown reason, check GitHub", stuck: true) != nil)
    }

    @Test func lookSurvivesRestart() {
        let name = UUID().uuidString, d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let q = Queue(dir: dir, defaults: d, gh: { _ in Data() }, notify: { _ in })
        #expect(q.theme == .system && q.darkness == 0.75 && q.lightness == 0)
        q.theme = .dark; q.darkness = 0; q.lightness = 0.4; q.foldedRepos = ["a/b"]   // 0 must not read back as unset
        let again = Queue(dir: dir, defaults: d, gh: { _ in Data() }, notify: { _ in })
        #expect(again.theme == .dark && again.darkness == 0 && again.lightness == 0.4 && again.foldedRepos == ["a/b"])
    }

    // Adds my approved, non-draft PRs; one removed by hand isn't added back.
    @Test func autoAdd() async {
        func ref(_ n: Int, draft: Bool = false, review: String = "APPROVED") -> String {
            #"{"url":"\#(url(n))","number":\#(n),"title":"PR \#(n)","isDraft":\#(draft),"baseRefName":"main","reviewDecision":"\#(review)"}"#
        }
        gh.mine = "[\(ref(1)), \(ref(2, draft: true)), \(ref(3, review: "REVIEW_REQUIRED"))]"
        for n in 1...3 { gh.pr(n, "BLOCKED", checks: [buildRunning]) }
        let q = await makeQueue(gh)
        q.autoAdd = true
        await q.tick()
        #expect(q.queued == ["#1 PR 1"])
        q.dismiss(q.entry(1)!)
        await q.tick(mineMaxAge: 0)
        #expect(q.entries.isEmpty)
    }
}
