import Foundation
import Testing
@testable import PRQueue

// Full checks (Queue.tick) against a fake gh: what gets updated, merged, paused, and what is left alone.

func url(_ n: Int) -> String { "https://github.com/o/r/pull/\(n)" }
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

    func pr(_ n: Int, _ mergeState: String, base: String = "main", state: String = "OPEN",
            review: String? = "APPROVED", checks: [PRInfo.Check] = [buildOK]) {
        prs[url(n)] = PRInfo(number: n, title: "PR \(n)", state: state, isDraft: false, baseRefName: base,
                             headRefOid: "sha\(n)", mergeStateStatus: mergeState, statusCheckRollup: checks,
                             reviewDecision: review)
    }

    func run(_ a: [String]) throws -> Data {
        let n = a.count > 2 ? String(a[2].split(separator: "/").last ?? "") : ""
        switch (a[0], a[1]) {
        case ("pr", "view"):
            guard let p = prs[a[2]] else { throw GHError("no such PR") }
            return try JSONEncoder().encode(p)
        case ("pr", "list"): return Data(mine.utf8)
        case ("pr", "update-branch"):
            did.append("update \(n)")
            prs[a[2]]!.mergeStateStatus = "BLOCKED"; prs[a[2]]!.statusCheckRollup = [buildRunning]
        case ("pr", "merge"):
            // Must squash, and only the commit we looked at.
            #expect(Array(a.suffix(3)) == ["--squash", "--match-head-commit", prs[a[2]]!.headRefOid])
            did.append("merge \(n)"); onMerge()
            if let e = mergeError { throw GHError(e) }
            prs[a[2]]!.state = "MERGED"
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
    d.set("o/r", forKey: "repo")
    let q = Queue(dir: dir ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                  defaults: d, gh: { try await gh.run($0) },
                  notify: { s in MainActor.assumeIsolated { gh.notes.append(s) } })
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
        q.keepOrder = true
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

    @Test func addRejectsOtherRepoAndDuplicates() async {
        gh.pr(1, "CLEAN")
        let q = await makeQueue(gh, 1, 1)
        await q.add("https://github.com/x/y/pull/1", check: false)
        #expect(q.queued == ["#1 PR 1"])
        #expect(gh.notes == ["Not a o/r PR: https://github.com/x/y/pull/1"])
    }

    @Test func queueSurvivesRestart() async {
        gh.pr(1, "BLOCKED"); gh.pr(2, "BLOCKED")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _ = await makeQueue(gh, 2, 1, dir: dir)
        let again = await makeQueue(gh, dir: dir)
        #expect(again.queued == ["#2 PR 2", "#1 PR 1"])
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
