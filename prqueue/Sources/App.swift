import AppKit
import SwiftUI
import UserNotifications

// MARK: - gh

struct PRInfo: Codable {
    struct Check: Codable {
        var status: String?; let conclusion: String?; let state: String?
        var name: String? = nil, context: String? = nil   // check runs have a name, commit statuses a context
        var startedAt: String? = nil, completedAt: String? = nil
        var isRunning: Bool { (status != nil && status != "COMPLETED") || state == "PENDING" || state == "EXPECTED" }
    }
    var number: Int
    var title: String
    var state: String              // OPEN, MERGED, CLOSED
    var isDraft: Bool
    var baseRefName: String
    var headRefOid: String
    var mergeStateStatus: String   // BEHIND, CLEAN, BLOCKED, DIRTY, UNSTABLE, HAS_HOOKS, UNKNOWN, DRAFT
    var statusCheckRollup: [Check]
    var reviewDecision: String?    // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, or empty when no review is required
    struct Review: Codable { struct Who: Codable { let login: String }; let author: Who?; let state: String }
    var latestReviews: [Review]? = nil

    func ci(required: Set<String> = []) -> String { ciOf(statusCheckRollup, required: required) }
}

func ghCLI(_ args: [String]) async throws -> Data { try await runCLI(["gh"] + args) }

// Runs a command-line tool (args[0], found on PATH). A missing tool fails with code 127, from env.
func runCLI(_ args: [String], timeout: Double = 120) async throws -> Data {
    try await Task.detached {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        // GUI apps don't get the shell PATH.
        p.environment = ProcessInfo.processInfo.environment.merging(
            ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]) { _, new in new }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run()
        // Read stderr alongside stdout (a full stderr pipe would block gh), and kill it after the timeout:
        // a hung gh would otherwise hold the check open and every later check would be skipped.
        let errRead = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = await errRead.value
        p.waitUntilExit(); killer.cancel()
        if p.terminationReason == .uncaughtSignal {
            throw NSError(domain: "gh", code: -1, userInfo: [NSLocalizedDescriptionKey: "\(args[0]) timed out or was killed: \(args.prefix(3).joined(separator: " "))"])
        }
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "gh", code: Int(p.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: String(decoding: errData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        return data
    }.value
}

// What a notification is about. Each kind but problem can be switched off in Settings → Notifications.
enum NoteKind: String { case approved, merged, paused, blocked, added, problem }

struct Note {
    let kind: NoteKind
    let text: String
    var url: String?   // nil: no buttons
}

// Banner buttons. "pr" is for PRs still queued; "done" (merged) can only be opened.
let noteCategories: Set<UNNotificationCategory> = [
    UNNotificationCategory(identifier: "pr", actions: [
        UNNotificationAction(identifier: "open", title: "Open PR", options: [.foreground]),
        UNNotificationAction(identifier: "remove", title: "Remove from queue", options: [.destructive]),
    ], intentIdentifiers: []),
    UNNotificationCategory(identifier: "done", actions: [
        UNNotificationAction(identifier: "open", title: "Open PR", options: [.foreground]),
    ], intentIdentifiers: []),
]

func postNotification(_ note: Note) {
    let category = note.url == nil ? "" : note.kind == .merged ? "done" : "pr"
    postNotification(note.text, url: note.url, category: category)
}

// Inside PR Queue.app: real notifications under the app's own name. Run bare (swift run): osascript.
func postNotification(_ text: String, url: String? = nil, category: String = "") {
    if Bundle.main.bundleIdentifier != nil {
        let c = UNMutableNotificationContent()
        c.title = "PR Queue"; c.body = text
        c.categoryIdentifier = category
        if let url { c.userInfo = ["url": url] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        return
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    // Text goes in as an argument, not spliced into the script: a ' or " in a PR title broke the script.
    p.arguments = ["-e", "on run argv", "-e", "display notification (item 1 of argv) with title \"PR Queue\"",
                   "-e", "end run", "--", text]
    try? p.run()
}

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    // Button id ("open", "remove", or the default click) and the PR link. Set once the menu controller exists.
    var onAction: (String, String) -> Void = { _, _ in }

    // Show banners even though the app counts as "in front" while its panel is open.
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let url = r.notification.request.content.userInfo["url"] as? String {
            let id = r.actionIdentifier
            DispatchQueue.main.async { self.onAction(id, url) }
        }
        done()
    }
}

// MARK: - Decision (pure, self-tested)

enum Action: Equatable {
    case done, update, merge, wait(String), pause(String)
    var isPause: Bool { if case .pause = self { return true } else { return false } }
}

// ci = required checks, or all checks if the branch requires none: pass / pending / fail / none.
func decide(_ i: PRInfo, ci: String) -> Action {
    if i.state == "MERGED" { return .done }
    if i.state == "CLOSED" { return .pause("closed") }
    if i.isDraft { return .pause("draft") }
    switch i.mergeStateStatus {
    case "BEHIND": return .update
    case "CLEAN", "UNSTABLE", "HAS_HOOKS": return .merge     // UNSTABLE = only non-required checks failing
    case "DIRTY": return .pause("conflict")
    case "BLOCKED":
        if ci == "fail" { return .pause("blocked: a required check failed") }
        if i.reviewDecision == "CHANGES_REQUESTED" { return .pause("blocked: changes requested") }
        if ci == "pending" { return .wait("CI running") }
        if i.reviewDecision == "REVIEW_REQUIRED" { return .wait("review: waiting for approval") }
        // Often only for a moment, e.g. right after another PR merges and GitHub is still working out the new state.
        return .wait("blocked: unknown reason, check GitHub")
    default: return .wait("waiting: GitHub state \(i.mergeStateStatus)")  // UNKNOWN: GitHub still computing
    }
}

// Which PR to act on for one base branch. c = PRs not paused, in list order.
// Keep order: always the first. Any order: merge whatever is mergeable; otherwise keep one updated PR
// in flight and pick the next approved one with CI not failing. Never update several at once: each
// merge makes the others fall behind again, so their CI runs would be wasted.
func pick(_ c: [(action: Action, approved: Bool, ci: String)], keepOrder: Bool) -> Int? {
    if keepOrder { return c.isEmpty ? nil : 0 }
    if let k = c.firstIndex(where: { $0.action == .merge }) { return k }
    if c.contains(where: { $0.approved && $0.action == .wait("CI running") }) { return nil }
    return c.firstIndex { $0.action == .update && $0.approved && $0.ci != "fail" }
}

// CI over the required checks, by name. A required check missing from the list hasn't started yet: pending.
// No known required checks: all checks count.
// A check can run several times on one PR (e.g. validate_title reruns on every title edit).
// Like GitHub, only the latest run of each name counts; an old failure must not stick.
func latestRuns(_ all: [PRInfo.Check]) -> [PRInfo.Check] {
    let named = Dictionary(grouping: all.filter { ($0.name ?? $0.context) != nil }, by: { $0.name ?? $0.context! })
        .compactMap { $0.value.max { ($0.startedAt ?? $0.completedAt ?? "") < ($1.startedAt ?? $1.completedAt ?? "") } }
    return named + all.filter { ($0.name ?? $0.context) == nil }
}

let failedStates: Set<String> = ["FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "ERROR"]

func ciOf(_ all: [PRInfo.Check], required: Set<String>) -> String {
    let checks = latestRuns(all)
    let cs = required.isEmpty ? checks
        : checks.filter { required.contains($0.name ?? $0.context ?? "") }
    if cs.contains(where: { failedStates.contains($0.conclusion ?? $0.state ?? "") }) { return "fail" }
    let seen = Set(cs.compactMap { $0.name ?? $0.context })
    if !required.isSubset(of: seen) { return "pending" }
    if cs.contains(where: \.isRunning) { return "pending" }
    return cs.isEmpty ? "none" : "pass"
}


// MARK: - Model

struct PRRef: Decodable {
    let url: String
    let number: Int
    let title: String
    let isDraft: Bool
    let baseRefName: String?
    let reviewDecision: String?
    let statusCheckRollup: [PRInfo.Check]?
    var ci: String? = nil   // filled after fetching, from the branch's required checks
    var repo: String { repoOf(url) ?? "" }
}

// "https://github.com/Owner/repo/pull/6800" → "Owner/repo"
func repoOf(_ url: String) -> String? {
    let parts = URL(string: url)?.pathComponents ?? []   // ["/", "Owner", "repo", "pull", "6800"]
    return parts.count >= 3 ? "\(parts[1])/\(parts[2])" : nil
}

// "owner/repo", or any GitHub link inside the repo → "owner/repo". nil if it's neither.
func parseRepo(_ raw: String) -> String? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = ((s.contains("github.com") ? repoOf(s) : s) ?? "").split(separator: "/")
    guard parts.count == 2, !s.contains(" ") else { return nil }
    return parts.joined(separator: "/")
}

// "DrivetrainAi/tesseract" → "tesseract", for menu headers.
func repoName(_ repo: String) -> String { String(repo.split(separator: "/").last ?? "") }

// gh missing (env exits 127) or not logged in. nil: some other failure, like one PR or the network.
func ghProblemOf(_ error: Error) -> String? {
    let e = error as NSError
    if e.code == 127 { return "gh isn't installed" }
    let m = e.localizedDescription.lowercased()
    let loggedOut = ["gh auth login", "bad credentials", "authentication", "not logged", "token is invalid"].contains { m.contains($0) }
    return loggedOut ? "gh is logged out" : nil
}

// Version strings compared number by number, so 1.10 is newer than 1.9.
func isNewer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

struct Entry: Codable {
    let url: String
    var base: String      // target branch; refreshed every check
    var title: String
    var status = "queued"
    var paused = false
    var review: String?   // optional so queue.json from older builds still loads
    var ci: String?
    var stuckNotified: Bool?   // already told you it's approved, CI passed, and still blocked
    var approvers: [String]?   // for the hover text
    var failedChecks: [String]?
    var ciSince: Date?         // earliest start among checks still running
    var mergeMethod: MergeMethod?   // nil: the default from Settings

    var repo: String { repoOf(url) ?? "" }
    // PRs merge one at a time per target branch. `main` in two repos are two separate lines.
    var branchKey: String { "\(repo.lowercased())|\(base)" }
}

enum MergeMethod: String, Codable, CaseIterable {
    case squash, merge
    var label: String { self == .squash ? "Squash" : "Merge commit" }
}

struct Merged: Codable {
    let url: String, title: String, base: String
    let at: Date
    let byApp: Bool            // false: someone merged it on GitHub while it was queued
}

// Reads a saved JSON list. An unreadable file is moved aside (never overwritten) and reported.
func loadList<T: Decodable>(_ file: URL, _ what: String) -> [T] {
    guard let d = try? Data(contentsOf: file) else { return [] }
    if let v = try? JSONDecoder().decode([T].self, from: d) { return v }
    let bad = file.deletingPathExtension().appendingPathExtension("bad-\(Int(Date().timeIntervalSince1970)).json")
    try? FileManager.default.moveItem(at: file, to: bad)
    postNotification("Couldn't read the saved \(what). Kept it as \(bad.lastPathComponent); starting empty.")
    return []
}

// .atomic: write a temp file, then rename. A kill mid-write leaves the old file, never half of one.
func saveList<T: Encodable>(_ list: [T], _ file: URL, _ what: String) {
    do { try JSONEncoder().encode(list).write(to: file, options: .atomic) }
    catch { postNotification("Couldn't save the \(what): \(error.localizedDescription)") }
}

// Order only matters among PRs into the same branch, so moves swap with those. by: -1 up, +1 down.
// Drag and drop: url takes target's place in their merge line; the PRs between shift by one.
// Different lines (or unknown urls): no change.
func moved(_ list: [Entry], _ url: String, onto target: String) -> [Entry] {
    guard let key = list.first(where: { $0.url == url })?.branchKey else { return list }
    let slots = list.indices.filter { list[$0].branchKey == key }
    var line = slots.map { list[$0] }
    guard let from = line.firstIndex(where: { $0.url == url }), let to = line.firstIndex(where: { $0.url == target }) else { return list }
    line.insert(line.remove(at: from), at: to)
    var l = list
    for (slot, e) in zip(slots, line) { l[slot] = e }
    return l
}

@MainActor
final class Queue {
    var onChange: () -> Void = {}
    var entries: [Entry] = [] { didSet { save(); onChange() } }
    var running = true { didSet { onChange() } }
    // Branches (Entry.branchKey) that merge strictly in list order. Others: whichever approved PR is ready first.
    var keepOrder: Set<String> = [] {
        didSet { defaults.set(Array(keepOrder), forKey: "keepOrderBranches"); onChange() }
    }
    // How PRs merge unless a PR says otherwise (Entry.mergeMethod).
    var mergeMethod = MergeMethod.squash {
        didSet { defaults.set(mergeMethod.rawValue, forKey: "mergeMethod"); onChange() }
    }
    // PRQUEUE_DIR: a separate queue to try things on, without touching your real one.
    nonisolated static let appDir = ProcessInfo.processInfo.environment["PRQUEUE_DIR"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PRQueue")
    private let file: URL
    private let mergedFile: URL
    // Tests pass a temp folder, their own defaults and a fake gh.
    private let defaults: UserDefaults
    private let ghRaw: ([String]) async throws -> Data

    // Set while gh is missing or logged out: then every call fails, so the panel shows one banner for it.
    var ghProblem: String? { didSet { if ghProblem != oldValue { onChange() } } }

    // Every gh call goes through here, so any call can notice gh broke and any success clears it.
    func gh(_ args: [String]) async throws -> Data {
        do {
            let d = try await ghRaw(args)
            ghProblem = nil
            return d
        } catch {
            if let p = ghProblemOf(error) { ghProblem = p }
            throw error
        }
    }
    let notify: (Note) -> Void

    // Kinds switched off in Settings → Notifications.
    var mutedNotes: Set<String> = [] {
        didSet { defaults.set(Array(mutedNotes), forKey: "mutedNotes"); onChange() }
    }

    private func tell(_ kind: NoteKind, _ text: String, _ url: String) {
        if mutedNotes.contains(kind.rawValue) { return }
        notify(Note(kind: kind, text: text, url: url))
    }

    // What was merged while queued, newest last. Kept 30 days.
    var merged: [Merged] = [] { didSet { saveList(merged, mergedFile, "merge history"); onChange() } }

    // Settings → Auto-add my approved PRs. Removing a PR by hand stops it being auto-added again.
    var autoAdd = false {
        didSet { defaults.set(autoAdd, forKey: "autoAdd"); onChange() }
    }
    private var dismissed: Set<String> = [] {
        didSet { defaults.set(Array(dismissed), forKey: "dismissed") }
    }

    init(dir: URL = Queue.appDir, defaults: UserDefaults = .standard,
         gh: @escaping ([String]) async throws -> Data = ghCLI, notify: @escaping (Note) -> Void = postNotification) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("queue.json"); mergedFile = dir.appendingPathComponent("merged.json")
        self.defaults = defaults; self.ghRaw = gh; self.notify = notify
        autoAdd = defaults.bool(forKey: "autoAdd")
        dismissed = Set(defaults.stringArray(forKey: "dismissed") ?? [])
        mergeMethod = defaults.string(forKey: "mergeMethod").flatMap(MergeMethod.init) ?? .squash
        entries = loadList(file, "queue")
        // Older builds had one Keep order switch for all branches: on → every branch queued now.
        mutedNotes = Set(defaults.stringArray(forKey: "mutedNotes") ?? [])
        keepOrder = Set(defaults.stringArray(forKey: "keepOrderBranches")
            ?? (defaults.bool(forKey: "keepOrder") ? entries.map(\.branchKey) : []))
        // Older builds kept one repo under "repo", or used DrivetrainAi/tesseract when unset: carry over
        // the saved one, else the repos of PRs already queued.
        repos = defaults.stringArray(forKey: "repos") ?? defaults.string(forKey: "repo").map { [$0] }
            ?? entries.map(\.repo).reduce(into: []) { if !$1.isEmpty && !$0.contains($1) { $0.append($1) } }
        merged = loadList(mergedFile, "merge history").filter { Date().timeIntervalSince($0.at) < 30 * 86400 }
    }

    func start() {
        // Every 60s while anything is queued (approvals, pushes and fixes happen on GitHub and need catching),
        // or while auto-add is on (it has to notice new approvals).
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in if !self.entries.isEmpty || self.autoAdd { await self.tick(mineMaxAge: 0) } }
        }
        Task { await tick() }   // also loads my PRs, so Your PRs is ready before the panel opens
    }

    private func save() { saveList(entries, file, "queue") }

    private func recordMerge(_ e: Entry, byApp: Bool) {
        merged.append(Merged(url: e.url, title: e.title, base: e.base, at: Date(), byApp: byApp))
        remove(e); tell(.merged, "Merged \(e.title)", e.url)
    }

    // Removed from the menu by hand: don't auto-add it again.
    func dismiss(_ e: Entry) { dismissed.insert(e.url); remove(e) }

    private func autoAddMine() async {
        let queued = Set(entries.map(\.url))
        for p in mine where p.reviewDecision == "APPROVED" && !p.isDraft && !queued.contains(p.url) && !dismissed.contains(p.url) {
            await add(p.url, check: false)
            if let e = entries.first(where: { $0.url == p.url }) { tell(.added, "Auto-added \(e.title)", e.url) }
        }
    }

    // My open PRs in every repo, for Your PRs and auto-add. Others' PRs are added by link.
    var mine: [PRRef] = []
    private var mineAt: Date?       // when mine was last fetched
    // Repos whose open PRs Your PRs lists. Set in Settings; a PR link from a new repo adds that repo.
    var repos: [String] = [] {
        didSet { defaults.set(repos, forKey: "repos"); mine = []; mineAt = nil; browseLoaded = false; onChange() }
    }
    func hasRepo(_ r: String) -> Bool { repos.contains { $0.lowercased() == r.lowercased() } }

    var browseLoaded = false        // false: Your PRs hasn't loaded yet ("Loading…", not "None")
    private var browsing = false

    // Skipped if fetched within maxAge. `--author @me` goes through GitHub search (30 calls/min).
    private func refreshMine(maxAge: TimeInterval) async {
        if let t = mineAt, Date().timeIntervalSince(t) < maxAge { return }
        guard !browsing else { return }
        browsing = true; defer { browsing = false }
        // One list per repo, all at once. A repo that fails (no access, renamed) is left out, not fatal;
        // if every repo fails (offline), keep the old list.
        let lists = await withTaskGroup(of: (String, [PRRef]?).self) { g in
            for r in repos {
                g.addTask {
                    let d = try? await self.gh(["pr", "list", "-R", r, "--author", "@me", "--state", "open", "--limit", "200",
                        "--json", "url,number,title,isDraft,baseRefName,reviewDecision,statusCheckRollup"])
                    return (r, d.flatMap { try? JSONDecoder().decode([PRRef].self, from: $0) })
                }
            }
            var out: [String: [PRRef]] = [:]
            for await (r, m) in g { out[r] = m }
            return out
        }
        if repos.isEmpty || lists.values.contains(where: { $0 != nil }) {
            let m = repos.flatMap { lists[$0].flatMap { $0 } ?? [] }
            mine = m; mineAt = Date(); browseLoaded = true; onChange()
            mine = await withCI(m); onChange()
        }
        // Only the grey line uses it, so it doesn't hold up the list.
        if login == nil, let d = try? await gh(["api", "user", "-q", ".login"]) {
            login = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            onChange()
        }
    }

    // CI marks need each target branch's required checks; look up all (repo, branch) pairs at once.
    private func withCI(_ prs: [PRRef]) async -> [PRRef] {
        func key(_ p: PRRef) -> String { "\(p.repo)|\(p.baseRefName ?? "")" }
        let required = await withTaskGroup(of: (String, Set<String>?).self) { g in
            for p in prs where p.baseRefName != nil {
                g.addTask { await (key(p), self.requiredChecks(p.repo, p.baseRefName!)) }   // cached: repeats are free
            }
            var r: [String: Set<String>?] = [:]
            for await (k, names) in g { r[k] = names }
            return r
        }
        var prs = prs
        for k in prs.indices {
            if case let req?? = required[key(prs[k])] { prs[k].ci = ciOf(prs[k].statusCheckRollup ?? [], required: req) }
        }
        return prs
    }

    func add(_ raw: String, check: Bool = true) async {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !entries.contains(where: { $0.url == url }) else { return }
        guard let repo = repoOf(url) else { notify(Note(kind: .problem, text: "Not a PR link: \(url)")); return }
        dismissed.remove(url)   // added by hand: auto-add may track it again
        do {
            let i = try await view(url)
            entries.append(Entry(url: url, base: i.baseRefName, title: "#\(i.number) \(i.title)"))
            if !hasRepo(repo) { repos.append(repo) }   // so Your PRs lists your PRs there too
            if check { await tick() }
        } catch { notify(Note(kind: .problem, text: "Can't add \(url): \(error.localizedDescription)")) }
    }

    func move(_ url: String, onto e: Entry) { entries = moved(entries, url, onto: e.url); Task { await tick() } }

    func remove(_ e: Entry) { entries.removeAll { $0.url == e.url } }

    // Flips one PR between squash and merge commit. Back to the default stores nil, so it follows later changes.
    func toggleMergeMethod(_ e: Entry) {
        let next: MergeMethod = (e.mergeMethod ?? mergeMethod) == .squash ? .merge : .squash
        set(e.url) { $0.mergeMethod = next == mergeMethod ? nil : next }
    }

    private func set(_ url: String, _ f: (inout Entry) -> Void) {
        if let k = entries.firstIndex(where: { $0.url == url }) { f(&entries[k]) }
    }

    private func view(_ url: String) async throws -> PRInfo {
        try JSONDecoder().decode(PRInfo.self, from: try await gh(["pr", "view", url, "--json",
            "number,title,state,isDraft,baseRefName,headRefOid,mergeStateStatus,statusCheckRollup,reviewDecision,latestReviews"]))
    }

    // Required checks for a branch, from branch protection plus rulesets. Read from the branch, not the PR:
    // gh pr checks --required leaves out a required check while it's still running.
    // Kept 10 minutes: branch settings rarely change, and each lookup is 2 API calls.
    private var requiredCache: [String: (names: Set<String>, at: Date)] = [:]

    // nil = lookup failed: CI is unknown, and the check won't act on that branch. Only successes are cached,
    // so an empty set always means "this branch requires no checks", never "GitHub didn't answer".
    private func requiredChecks(_ repo: String, _ base: String) async -> Set<String>? {
        let key = "\(repo)|\(base)"
        if let c = requiredCache[key], Date().timeIntervalSince(c.at) < 600 { return c.names }
        func lines(_ d: Data) -> [String] { String(decoding: d, as: UTF8.self).split(separator: "\n").map(String.init) }
        guard let prot = try? await gh(["api", "repos/\(repo)/branches/\(base)",
                                        "-q", ".protection.required_status_checks.contexts // [] | .[]"]),
              let rules = try? await gh(["api", "repos/\(repo)/rules/branches/\(base)", "-q",
                                         ".[] | select(.type == \"required_status_checks\") | .parameters.required_status_checks[].context"])
        else { return nil }
        let names = Set(lines(prot) + lines(rules))
        requiredCache[key] = (names, Date())
        return names
    }

    private var ticking = false
    var lastChecked: Date?
    var login: String?   // the GitHub account gh acts as; read once

    // Approved + CI passed + still blocked: tell once, but only on the second check in a row,
    // since GitHub shows this for a moment right after another PR merges.
    private func setWait(_ e: Entry, _ why: String) {
        let stuck = why.hasPrefix("blocked: unknown")
        let prev = entries.first(where: { $0.url == e.url })
        if stuck, prev?.status == why, prev?.stuckNotified != true {
            tell(.blocked, "Approved and CI passed, but merge is blocked: \(e.title)", e.url)
            set(e.url) { $0.stuckNotified = true }
        }
        set(e.url) { $0.status = why; if !stuck { $0.stuckNotified = nil } }
    }

    // Refresh the dots on every PR, then act on at most one PR per base branch (see pick()).
    // mineMaxAge: the 60s timer refetches my PRs every time; menu opens and clicks reuse a list under 2 min old.
    func tick(mineMaxAge: TimeInterval = 120) async {
        guard !ticking else { return }
        ticking = true; defer { ticking = false }
        await refreshMine(maxAge: mineMaxAge)
        if autoAdd { await autoAddMine() }
        // All queued PRs at once: ~1s total instead of ~1s per PR.
        let fetched = await withTaskGroup(of: (String, PRInfo?).self) { g in
            for e in entries { g.addTask { await (e.url, try? self.view(e.url)) } }
            var r: [String: PRInfo] = [:]
            for await (url, i) in g { r[url] = i }
            return r
        }
        var infos: [String: PRInfo] = [:]
        var unknownCI: Set<String> = []   // branches whose required checks couldn't be read this time
        for e in entries {
            guard let i = fetched[e.url] else { continue }
            infos[e.url] = i
            // The target branch can change on GitHub, so take it fresh every check.
            let required = await requiredChecks(e.repo, i.baseRefName)
            let ci = required.map { i.ci(required: $0) } ?? "unknown"
            if required == nil { unknownCI.insert("\(e.repo.lowercased())|\(i.baseRefName)") }
            // nil = first check after adding; don't announce an approval that was already there.
            if let old = e.review, old != "APPROVED", i.reviewDecision == "APPROVED" { tell(.approved, "Approved: \(e.title)", e.url) }
            let runs = latestRuns(i.statusCheckRollup)
            let iso = ISO8601DateFormatter()
            set(e.url) {
                $0.base = i.baseRefName; $0.review = i.reviewDecision ?? ""; $0.ci = ci
                $0.approvers = (i.latestReviews ?? []).filter { $0.state == "APPROVED" }.compactMap { $0.author?.login }
                $0.failedChecks = runs.filter { failedStates.contains($0.conclusion ?? $0.state ?? "") }
                    .compactMap { c in (c.name ?? c.context).map { required?.contains($0) == true ? $0 : "\($0) (not required)" } }
                $0.ciSince = runs.filter(\.isRunning).compactMap { $0.startedAt.flatMap(iso.date(from:)) }.min()
            }
            // Pauses are all automatic, so lift one once GitHub no longer gives a reason for it.
            if e.paused, required != nil, !decide(i, ci: ci).isPause { set(e.url) { $0.paused = false; $0.status = "queued" } }
        }
        lastChecked = Date(); onChange()
        guard running else { return }
        for (key, group) in Dictionary(grouping: entries.filter { !$0.paused }, by: \.branchKey) {
            // Without the required checks we can't tell pass from fail: don't update, merge or pause here.
            if unknownCI.contains(key) {
                for e in group { set(e.url) { $0.status = "error: couldn't read required checks for \(e.base)" } }
                continue
            }
            // Merged or paused (closed, draft, conflict, failed check, changes requested): every PR, not just the one picked.
            var live: [(e: Entry, i: PRInfo, a: Action)] = []
            for e in group {
                guard let i = infos[e.url] else { set(e.url) { $0.status = "error: gh pr view failed" }; continue }
                switch decide(i, ci: e.ci ?? "unknown") {
                case .done: recordMerge(e, byApp: false)
                case .pause(let why): set(e.url) { $0.paused = true; $0.status = why }; tell(.paused, "Paused \(e.title): \(why)", e.url)
                case let a: live.append((e, i, a))
                }
            }
            let k = pick(live.map { ($0.a, ["APPROVED", ""].contains($0.e.review ?? "?"), $0.e.ci ?? "none") },
                         keepOrder: keepOrder.contains(key))
            for (n, x) in live.enumerated() where n != k {
                if case .wait(let why) = x.a { setWait(x.e, why) } else { set(x.e.url) { $0.status = "queued" } }
            }
            guard let k else { continue }
            let (e, i, a) = live[k]
            // Earlier gh calls in this check took seconds; you may have removed this PR or turned Running off.
            guard running, let now = entries.first(where: { $0.url == e.url }), !now.paused, now.branchKey == key else { continue }
            do {
                switch a {
                case .update:
                    _ = try await gh(["pr", "update-branch", e.url])
                    set(e.url) { $0.status = "updating: waiting for CI on the updated branch" }
                case .merge:
                    // --match-head-commit: refuse if someone pushed since we looked.
                    let how = now.mergeMethod ?? mergeMethod   // now: you may have changed it during this check
                    _ = try await gh(["pr", "merge", e.url, "--\(how.rawValue)", "--match-head-commit", i.headRefOid])
                    recordMerge(e, byApp: true)
                case .wait(let why):
                    setWait(e, why)
                default: break
                }
            } catch {
                // Transient (network, race with another merge): retry next tick.
                set(e.url) { $0.status = "error: \(error.localizedDescription.prefix(80))" }
            }
        }
    }
}

// MARK: - UI

// Borderless panels can't take keys by default; this one needs them for ⌘R, ⌘, and Esc.
final class QueuePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// Owns the menu bar icon, the panel under it, the Settings window and updates.
// ObservableObject: the panel's SwiftUI view redraws whenever the queue changes.
@MainActor
final class MenuController: NSObject, ObservableObject, NSWindowDelegate {
    // With PRQUEUE_DIR, settings go to their own store too, so a test run can't change your real ones.
    let q = Queue(defaults: ProcessInfo.processInfo.environment["PRQUEUE_DIR"] == nil ? .standard
                  : UserDefaults(suiteName: "local.prqueue.scratch")!)
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var panel: QueuePanel!

    override init() {
        super.init()
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        panel = makePanel()
        q.start()
        // First run, or `open -a "PR Queue" --args --settings`.
        if q.repos.isEmpty || CommandLine.arguments.contains("--settings") { DispatchQueue.main.async { self.openSetup() } }
        if CommandLine.arguments.contains("--paused") { q.running = false }   // look, don't touch
        // `--panel`: open the panel at launch (for screenshots and testing).
        if CommandLine.arguments.contains("--panel") { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.showPanel() } }
        // Once a day, plus shortly after launch (after the first check, which also needs gh).
        Timer.scheduledTimer(withTimeInterval: 86400, repeats: true) { _ in Task { @MainActor in await self.checkForUpdate() } }
        Task { try? await Task.sleep(for: .seconds(10)); await checkForUpdate() }
        q.onChange = { [weak self] in
            guard let self else { return }
            refreshIcon()
            guard panel.isVisible else { return }   // hidden: skip the redraw; showPanel catches up
            objectWillChange.send()
            DispatchQueue.main.async { self.placePanel() }   // after SwiftUI lays out the new content
        }
        refreshIcon()
    }

    func refreshIcon() {
        let alert = q.ghProblem != nil || q.entries.contains(where: \.paused)
        item.button?.image = NSImage(systemSymbolName: alert ? "exclamationmark.triangle" : "arrow.triangle.merge",
                                     accessibilityDescription: "PR Queue")
        item.button?.title = q.entries.isEmpty ? "" : " \(q.entries.count)"
        item.button?.imagePosition = .imageLeading
    }

    // MARK: Panel

    private func makePanel() -> QueuePanel {
        let p = QueuePanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isFloatingPanel = true; p.level = .popUpMenu
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Built once, at launch: a view built at open time measured 0×0 (an empty panel), and rebuilding cost ~40 ms.
        p.contentView = NSHostingView(rootView: PanelView(c: self))
        // Clicking anywhere else takes key focus away: close, like a menu.
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: p, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hidePanel() }
        }
        return p
    }

    @objc func togglePanel() { panel.isVisible ? hidePanel() : showPanel() }

    // The view doesn't redraw while hidden; this one redraw brings it up to date.
    func showPanel() {
        objectWillChange.send()
        placePanel()
        DispatchQueue.main.async { self.placePanel() }   // again once SwiftUI has measured the list
        panel.makeKeyAndOrderFront(nil)
        item.button?.highlight(true)
        Task { await q.tick() }   // opening starts a check; it doesn't wait for it
    }

    func hidePanel() {
        panel.orderOut(nil)
        item.button?.highlight(false)
    }

    // Right under the icon, the content's own height, kept on screen.
    private func placePanel() {
        guard let button = item.button, let bw = button.window, let view = panel.contentView else { return }
        let size = view.fittingSize
        let icon = bw.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = (bw.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let x = min(max(icon.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
        panel.setFrame(NSRect(x: x, y: icon.minY - 6 - size.height, width: size.width, height: size.height), display: true)
    }

    // MARK: Actions (the panel calls these)

    func open(_ url: String) {
        hidePanel()
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    func addFromClipboard() {
        guard let s = NSPasteboard.general.string(forType: .string) else { return }
        Task { await q.add(s) }
    }

    func copyNumber(_ url: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(URL(string: url)?.lastPathComponent ?? "", forType: .string)
    }

    // A click on a notification or one of its buttons.
    func noteAction(_ action: String, _ url: String) {
        if action != "remove" { open(url); return }
        if let e = q.entries.first(where: { $0.url == url }) { q.dismiss(e) }
    }

    @objc func checkNow() { Task { await q.tick() } }
    func quit() { NSApp.terminate(nil) }

    // A new window each time, so it shows current settings.
    private var setupWindow: NSWindow?
    @objc func openSetup() {
        hidePanel()
        setupWindow?.close()
        let m = SettingsModel(q) { [weak self] in self?.checkUpdatesNow() }
        let host = NSHostingController(rootView: SettingsView(m: m))
        host.sizingOptions = [.minSize]   // SwiftUI sets the smallest size only, so the window can grow
        let w = NSWindow(contentViewController: host)
        w.title = "PR Queue Settings"; w.isReleasedWhenClosed = false
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true; w.titleVisibility = .hidden
        w.isOpaque = false; w.backgroundColor = .clear   // let the blur show what's behind
        w.toolbar = NSToolbar(); w.toolbarStyle = .unified   // empty: places the window buttons like other apps
        w.delegate = self   // windowWillClose drops it, so its ~19 MB of views are freed
        setupWindow = w
        NSApp.activate(ignoringOtherApps: true)   // a menu bar app must come forward for its window to show
        w.makeKeyAndOrderFront(nil)
        // After showing: SwiftUI shrinks a new window to its smallest size. Reopen where you last left it.
        if !w.setFrameUsingName("Settings") { w.setContentSize(NSSize(width: 780, height: 560)); w.center() }
        w.setFrameAutosaveName("Settings")
    }

    func windowWillClose(_ n: Notification) {
        if (n.object as? NSWindow) === setupWindow { setupWindow = nil }
    }

    // MARK: Updates

    // Newest prqueue-v* release in the repo named by PRQReleasesRepo in Info.plist. Read through gh, so a
    // private repo works too.
    @Published private(set) var update: (version: String, page: String)?
    @Published private(set) var updating = false

    private func checkForUpdate(tellIfNone: Bool = false) async {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let repo = info["PRQReleasesRepo"] as? String, let mine = info["CFBundleShortVersionString"] as? String,
              let d = try? await q.gh(["api", "repos/\(repo)/releases", "-q",
                  #"[.[] | select((.tag_name | startswith("prqueue-v")) and (.draft | not) and (.prerelease | not))][0] | "\(.tag_name)\t\(.html_url)""#])
        else { if tellIfNone { postNotification("Couldn't check for updates.") }; return }
        let f = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t")
        guard f.count == 2 else { return }
        let latest = String(f[0].dropFirst("prqueue-v".count))
        update = isNewer(latest, than: mine) ? (latest, String(f[1])) : nil
        if update == nil, tellIfNone { postNotification("PR Queue \(mine) is the latest version.") }
    }
    func checkUpdatesNow() { Task { await checkForUpdate(tellIfNone: true) } }

    // Homebrew installs: upgrade in place and relaunch. Otherwise (or if brew fails): open the release page.
    func installUpdate() {
        guard let u = update, !updating else { return }
        updating = true
        Task {
            defer { updating = false }
            // Installed from the .dmg: there's nothing to upgrade, so just open the download page.
            guard (try? await runCLI(["brew", "list", "--cask", "prqueue"])) != nil else {
                if let url = URL(string: u.page) { NSWorkspace.shared.open(url) }
                return
            }
            do {
                // brew upgrade skips refreshing taps it fetched within the last day, so it wouldn't see this release yet.
                _ = try await runCLI(["brew", "update", "--quiet"], timeout: 600)
                _ = try await runCLI(["brew", "upgrade", "--cask", "prqueue"], timeout: 600)
                // A child shell reopens the app after this copy quits (the one-copy guard would stop it sooner).
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", "sleep 1; open \"$0\"", Bundle.main.bundlePath]
                try p.run()
                NSApp.terminate(nil)
            } catch {
                postNotification("Couldn't update with Homebrew; opening the release page. \(error.localizedDescription.prefix(120))")
                if let url = URL(string: u.page) { NSWorkspace.shared.open(url) }
            }
        }
    }
}
