import Testing
import Foundation
@testable import PRQueue

// The pure rules: decide (what a PR needs), pick (which PR per branch), ciOf (required CI), moved (reorder).
@Test func pureRules() {
    func pr(_ s: String, state: String = "OPEN", checks: [PRInfo.Check] = [], review: String? = nil) -> PRInfo {
        PRInfo(number: 1, title: "t", state: state, isDraft: false, baseRefName: "main",
               headRefOid: "x", mergeStateStatus: s, statusCheckRollup: checks, reviewDecision: review)
    }
    let running = PRInfo.Check(status: "IN_PROGRESS", conclusion: nil, state: nil)
    let failed = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil)
    #expect(decide(pr("BEHIND"), ci: "pass") == .update)
    #expect(decide(pr("CLEAN"), ci: "pass") == .merge)
    #expect(decide(pr("UNSTABLE"), ci: "pass") == .merge)
    #expect(decide(pr("BLOCKED"), ci: "pending") == .wait("CI running"))
    #expect(decide(pr("BLOCKED", review: "REVIEW_REQUIRED"), ci: "pass") == .wait("review: waiting for approval"))
    #expect(decide(pr("BLOCKED", review: "REVIEW_REQUIRED"), ci: "fail") == .pause("blocked: a required check failed"))
    #expect(decide(pr("BLOCKED", review: "CHANGES_REQUESTED"), ci: "pending") == .pause("blocked: changes requested"))
    #expect(decide(pr("BLOCKED", review: "APPROVED"), ci: "pass") == .wait("blocked: unknown reason, check GitHub"))
    #expect(decide(pr("DIRTY"), ci: "pass") == .pause("conflict"))
    #expect(decide(pr("CLEAN", state: "MERGED"), ci: "pass") == .done)
    #expect(decide(pr("CLEAN", state: "CLOSED"), ci: "pass") == .pause("closed"))
    #expect(decide(pr("UNKNOWN"), ci: "pass") == .wait("waiting: GitHub state UNKNOWN"))
    let ok = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil)
    #expect(pr("CLEAN").ci() == "none")
    #expect(pr("CLEAN", checks: [ok]).ci() == "pass")
    #expect(pr("BLOCKED", checks: [ok, running]).ci() == "pending")
    #expect(pr("BLOCKED", checks: [running, failed]).ci() == "fail")
    let review = Action.wait("review: waiting for approval"), ciRun = Action.wait("CI running")
    // Any order: a PR waiting for review doesn't hold up the approved one behind it.
    #expect(pick([(.update, false, "pass"), (.update, true, "pass")], keepOrder: false) == 1)
    #expect(pick([(.update, false, "pass"), (.update, true, "pass")], keepOrder: true) == 0)
    // Mergeable wins over anything.
    #expect(pick([(.update, true, "pass"), (.merge, true, "pass")], keepOrder: false) == 1)
    // One in flight: don't update a second PR while an approved one runs CI.
    #expect(pick([(ciRun, true, "pending"), (.update, true, "pass")], keepOrder: false) == nil)
    // An unapproved PR running CI (author pushed) isn't in flight.
    #expect(pick([(ciRun, false, "pending"), (.update, true, "pass")], keepOrder: false) == 1)
    // Don't update a PR whose required CI failed, or when nothing is approved.
    #expect(pick([(.update, true, "fail"), (review, false, "pass")], keepOrder: false) == nil)
    #expect(pick([], keepOrder: true) == nil)
    #expect(repoOf("https://github.com/DrivetrainAi/tesseract/pull/6800") == "DrivetrainAi/tesseract")
    for ok in ["o/r", " o/r/ ", "https://github.com/o/r", "https://github.com/o/r/pull/1", "github.com/o/r"] {
        #expect(parseRepo(ok) == "o/r", "\(ok)")
    }
    for bad in ["", "o", "o/r/x", "o r/x", "https://github.com/o"] { #expect(parseRepo(bad) == nil, "\(bad)") }
    #expect(isNewer("1.10", than: "1.9") && isNewer("1.1", than: "1.0") && !isNewer("1.1", than: "1.1"))
    let q = [("a", "main"), ("x", "pre"), ("b", "main"), ("c", "main")].map { Entry(url: $0.0, base: $0.1, title: $0.0) }
    func urls(_ l: [Entry]) -> String { l.map(\.url).joined() }
    #expect(urls(moved(q, "b", onto: "a")) == "bxac")   // skips the preprod PR
    #expect(urls(moved(q, "a", onto: "b")) == "bxac")
    #expect(urls(moved(q, "a", onto: "c")) == "bxca")   // to the end; b and c shift up
    #expect(urls(moved(q, "c", onto: "a")) == "cxab")
    #expect(urls(moved(q, "a", onto: "x")) == "axbc")   // other branch: no change
    #expect(urls(moved(q, "a", onto: "zz")) == "axbc")
    let build = PRInfo.Check(status: "IN_PROGRESS", conclusion: nil, state: nil, name: "Build")
    let title = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil, name: "title")
    let sher = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil, name: "Sherlock")
    let req: Set<String> = ["Build", "title"]
    #expect(pr("BLOCKED", checks: [title, sher]).ci(required: req) == "pending")        // Build not started yet
    #expect(pr("BLOCKED", checks: [title, build, sher]).ci(required: req) == "pending")
    let built = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil, name: "Build")
    #expect(pr("UNSTABLE", checks: [title, built, sher]).ci(required: req) == "pass")   // non-required fail ignored
    // Latest run wins: an old failed validate_title followed by a passing rerun is a pass.
    let oldFail = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil, name: "title", startedAt: "2026-11-20T07:00:00Z")
    let newPass = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil, name: "title", startedAt: "2026-11-22T17:00:00Z")
    #expect(ciOf([oldFail, newPass], required: ["title"]) == "pass")
    #expect(ciOf([newPass, oldFail], required: ["title"]) == "pass")   // order in the list doesn't matter
    let newFail = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil, name: "title", startedAt: "2026-11-23T08:00:00Z")
    #expect(ciOf([oldFail, newPass, newFail], required: ["title"]) == "fail")
}

@Test func dropIndexes() {
    let h: [CGFloat] = [40, 60, 40]
    #expect(dropIndex(h, from: 0, by: 29) == 0 && dropIndex(h, from: 0, by: 31) == 1)
    #expect(dropIndex(h, from: 0, by: 81) == 2 && dropIndex(h, from: 0, by: 999) == 2)
    #expect(dropIndex(h, from: 2, by: -31) == 1 && dropIndex(h, from: 2, by: -999) == 0)
}
