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
    // Before BEHIND: falling behind must not lift these pauses, the reason is still there.
    if ci == "fail" { return .pause("blocked: a required check failed") }
    if i.reviewDecision == "CHANGES_REQUESTED" { return .pause("blocked: changes requested") }
    switch i.mergeStateStatus {
    case "BEHIND": return .update
    case "CLEAN", "HAS_HOOKS": return .merge
    // Some check isn't green. On a branch with required checks ci counts only those, so it's "pass" here.
    // On a branch with none, every check counts: wait for them.
    case "UNSTABLE": return ci == "pending" ? .wait("CI running") : .merge
    case "DIRTY": return .pause("conflict")
    case "BLOCKED":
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

// Any page of a PR (…/pull/12/files, ?query, #comment) → its plain link, so one PR is never queued twice. nil: not a PR.
func prLink(_ raw: String) -> String? {
    guard let u = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)), let scheme = u.scheme, let host = u.host else { return nil }
    let p = u.pathComponents   // ["/", "Owner", "repo", "pull", "6800", ...]
    guard p.count >= 5, p[3] == "pull", Int(p[4]) != nil else { return nil }
    return "\(scheme)://\(host)/\(p[1])/\(p[2])/pull/\(p[4])"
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

struct Entry: Codable, Equatable {
    let url: String
    var base: String      // target branch; refreshed every check
    var title: String
    var status = "queued"
    var paused = false
    var review: String?   // optional so queue.json from older builds still loads
    var ci: String?
    var notified: String?      // the status we already sent a notification about, so each problem is told once
    var approvers: [String]?   // for the hover text
    var failedChecks: [String]?
    var ciSince: Date?         // earliest start among checks still running
    var mergeMethod: MergeMethod?   // nil: the default from Settings
    var mergeQueueHead: String?     // the commit we put in GitHub's own merge queue

    var repo: String { repoOf(url) ?? "" }
    // PRs merge one at a time per target branch. `main` in two repos are two separate lines.
    var branchKey: String { "\(repo.lowercased())|\(base)" }
    // Its merge or update failed the same way twice: other PRs go first (see check()).
    var keepsFailing: Bool { notified == status && status.hasPrefix("error: ") }
}

// Why a PR needs you, for its row. nil: nothing to do but wait.
func reason(_ e: Entry) -> String? {
    switch e.status {
    case "draft": return "Draft: mark it ready for review"
    case "conflict": return "Conflicts with \(e.base)"
    case "closed": return "Closed without merging"
    case "blocked: changes requested": return "Changes requested"
    case "blocked: a required check failed":
        let failed = (e.failedChecks ?? []).filter { !$0.hasSuffix("(not required)") }
        return failed.isEmpty ? "A required check failed" : "Failed: \(failed.joined(separator: ", "))"
    case let s where s.hasPrefix("blocked: unknown"):   // often gone by the next check, so wait for the second
        return e.notified == e.status ? "GitHub blocks the merge. Open it to see why" : nil
    case let s where s.hasPrefix("dropped"): return "D" + s.dropFirst()
    case let s where s.hasPrefix("error: "): return String(s.dropFirst(7).prefix(1)).uppercased() + s.dropFirst(8)
    default: return e.paused ? e.status : nil
    }
}

enum ThemeChoice: String, CaseIterable {
    case system, light, dark
    var appearance: NSAppearance? {   // nil: follow macOS
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum MergeMethod: String, Codable, CaseIterable {
    case squash, merge, rebase
    var label: String { self == .merge ? "Merge commit" : short }
    var short: String { rawValue.capitalized }
}

struct Merged: Codable {
    let url: String, title: String, base: String
    let at: Date
    let byApp: Bool            // false: someone merged it on GitHub while it was queued
}

// Reads a saved JSON list. An unreadable file is moved aside (never overwritten) and reported.
func loadList<T: Decodable>(_ file: URL, _ what: String) -> [T] {
    guard FileManager.default.fileExists(atPath: file.path) else { return [] }
    if let d = try? Data(contentsOf: file), let v = try? JSONDecoder().decode([T].self, from: d) { return v }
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
    // Only on a real change: a check rewrites every entry, mostly with what it already had.
    var entries: [Entry] = [] { didSet { if entries != oldValue { save(); onChange() } } }
    var running = true {
        didSet {
            defaults.set(running, forKey: "running")
            if running && !started { started = true; defaults.set(true, forKey: "started") }
            onChange()
        }
    }
    // false on a new install until you press Start: nothing merges before you've been told that it will.
    private(set) var started = true
    // Branches (Entry.branchKey) that merge strictly in list order. Others: whichever approved PR is ready first.
    var keepOrder: Set<String> = [] {
        didSet { defaults.set(Array(keepOrder), forKey: "keepOrderBranches"); onChange() }
    }
    // How PRs merge unless a PR says otherwise (Entry.mergeMethod).
    var mergeMethod = MergeMethod.squash {
        didSet { defaults.set(mergeMethod.rawValue, forKey: "mergeMethod"); onChange() }
    }
    // Settings → General → Theme. MenuController applies it.
    var theme = ThemeChoice.system {
        didSet { defaults.set(theme.rawValue, forKey: "theme"); onChange() }
    }
    // How much black (dark mode) or white (light mode) is painted over the glass, 0 to 0.9.
    var darkness = 0.75 {
        didSet { defaults.set(darkness, forKey: "darkness"); onChange() }
    }
    var lightness = 0.0 {
        didSet { defaults.set(lightness, forKey: "lightness"); onChange() }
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

    // Repos folded in the panel's Your PRs list.
    var foldedRepos: Set<String> = [] {
        didSet { defaults.set(Array(foldedRepos), forKey: "foldedRepos"); onChange() }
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
        theme = defaults.string(forKey: "theme").flatMap(ThemeChoice.init) ?? .system
        darkness = defaults.object(forKey: "darkness") as? Double ?? darkness   // not double(forKey:): unset reads as 0
        lightness = defaults.object(forKey: "lightness") as? Double ?? lightness
        entries = loadList(file, "queue")
        // Older builds had one Keep order switch for all branches: on → every branch queued now.
        mutedNotes = Set(defaults.stringArray(forKey: "mutedNotes") ?? [])
        foldedRepos = Set(defaults.stringArray(forKey: "foldedRepos") ?? [])
        keepOrder = Set(defaults.stringArray(forKey: "keepOrderBranches")
            ?? (defaults.bool(forKey: "keepOrder") ? entries.map(\.branchKey) : []))
        // Older builds kept one repo under "repo", or used DrivetrainAi/tesseract when unset: carry over
        // the saved one, else the repos of PRs already queued.
        repos = defaults.stringArray(forKey: "repos") ?? defaults.string(forKey: "repo").map { [$0] }
            ?? entries.map(\.repo).reduce(into: []) { if !$1.isEmpty && !$0.contains($1) { $0.append($1) } }
        // Builds before 1.4 didn't save these and were always running.
        let usedBefore = !repos.isEmpty || !entries.isEmpty
        started = defaults.object(forKey: "started") as? Bool ?? usedBefore
        running = defaults.object(forKey: "running") as? Bool ?? usedBefore
        defaults.set(started, forKey: "started"); defaults.set(running, forKey: "running")
        merged = loadList(mergedFile, "merge history").filter { Date().timeIntervalSince($0.at) < 30 * 86400 }
    }

    func start() {
        // Every 60s while anything is queued (approvals, pushes and fixes happen on GitHub and need catching),
        // or while auto-add is on (it has to notice new approvals).
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            // My PRs are only needed fresh for auto-add; opening the panel refreshes them anyway.
            Task { @MainActor in if !self.entries.isEmpty || self.autoAdd { await self.tick(mineMaxAge: self.autoAdd ? 0 : 600) } }
        }
        Task { await tick() }   // also loads my PRs, so Your PRs is ready before the panel opens
    }

    private func save() { saveList(entries, file, "queue") }

    private func recordMerge(_ e: Entry, byApp: Bool) {
        merged.append(Merged(url: e.url, title: e.title, base: e.base, at: Date(), byApp: byApp))
        mine.removeAll { $0.url == e.url }   // else auto-add would queue it again from the list fetched before the merge
        remove(e); tell(.merged, "Merged \(e.title)", e.url)
    }

    // Shown at the top of the panel for a moment: a removal, or a link that couldn't be added.
    struct Notice { let id = UUID(); let text: String; var canUndo = false }
    private(set) var notice: Notice? { didSet { onChange() } }
    var holdNotice = false   // the pointer is on it
    private func show(_ n: Notice, seconds: Double = 3) {
        notice = n; holdNotice = false
        Task {
            repeat { try? await Task.sleep(for: .seconds(seconds)) } while holdNotice && notice?.id == n.id
            if notice?.id == n.id { notice = nil }
        }
    }

    // Undo outlives the message: it goes back through every removal until the panel closes.
    // One item per removal: a single PR, or a whole cleared queue.
    // after: the PR ahead of it in its merge line. Not an index: the list changes while the panel is open.
    private var removed: [[(entry: Entry, after: String?)]] = []
    func forgetRemoved() { removed = []; notice = nil }

    // Removed by hand: don't auto-add them again.
    func dismiss(_ e: Entry) { dismiss([e]) }
    func dismiss(_ list: [Entry]) {
        let urls = Set(list.map(\.url))
        let gone = entries.filter { urls.contains($0.url) }.map { (entry: $0, after: neighbor($0, -1)?.url) }
        guard let first = gone.first?.entry else { return }
        removed.append(gone)
        dismissed.formUnion(urls)
        entries.removeAll { urls.contains($0.url) }
        // Removing it here doesn't take it out of GitHub's own merge queue.
        let inGitHubQueue = gone.contains { $0.entry.mergeQueueHead != nil }
        let what = gone.count == 1 ? first.title : "\(gone.count) PRs from \(first.base)"
        show(Notice(text: inGitHubQueue ? "Removed, but GitHub's merge queue still has \(what)" : "Removed \(what)", canUndo: true))
    }

    // Added by hand: auto-add may track it again, and there's no removal left to undo.
    private func addedAgain(_ url: String) {
        dismissed.remove(url)
        guard removed.contains(where: { $0.contains { $0.entry.url == url } }) else { return }
        removed = removed.map { $0.filter { $0.entry.url != url } }.filter { !$0.isEmpty }
        if notice?.canUndo == true { notice = nil }
    }

    func undoRemove() {
        guard let batch = removed.popLast() else { return }
        notice = nil
        var list = entries
        for r in batch where !list.contains(where: { $0.url == r.entry.url }) {
            // Behind the PR it followed; if that one is gone (merged), at the front of its line.
            let k = list.firstIndex { $0.url == r.after }.map { $0 + 1 }
                ?? list.firstIndex { $0.branchKey == r.entry.branchKey } ?? list.count
            list.insert(r.entry, at: k)
        }
        dismissed.subtract(batch.map(\.entry.url))
        entries = list
        Task { await tick() }
    }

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
            for r in Set(m.map(\.repo)) { await loadAllowedMethods(r) }   // for the right-click menu in Your PRs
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
            var seen: Set<String> = []   // once per branch: tasks started together would all miss the cache
            for p in prs where p.baseRefName != nil && seen.insert(key(p)).inserted {
                g.addTask { await (key(p), self.requiredChecks(p.repo, p.baseRefName!)) }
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

    // From Your PRs: that list already has what the row shows, so it goes in at once and the check follows.
    // how: set before the check, which may merge it right away. nil: the default.
    func add(_ pr: PRRef, with how: MergeMethod? = nil) async {
        guard let base = pr.baseRefName else { return await add(pr.url, with: how) }
        guard !entries.contains(where: { $0.url == pr.url }) else { return }
        addedAgain(pr.url)
        entries.append(Entry(url: pr.url, base: base, title: "#\(pr.number) \(pr.title)", review: pr.reviewDecision, ci: pr.ci, mergeMethod: how))
        await tick()
    }

    func add(_ raw: String, with how: MergeMethod? = nil, check: Bool = true) async {
        guard let url = prLink(raw), let repo = repoOf(url) else {
            return addFailed("That isn't a PR link")   // not echoed: the clipboard may hold anything
        }
        guard !adding.contains(url) else { return }
        // GitHub ignores letter case in owner and repo names.
        if let e = entries.first(where: { $0.url.lowercased() == url.lowercased() }) { return show(Notice(text: "Already queued: \(e.title)")) }
        adding.append(url); defer { adding.removeAll { $0 == url } }
        addedAgain(url)
        do {
            let i = try await view(url)
            guard !entries.contains(where: { $0.url == url }) else { return }   // added twice while gh was answering
            entries.append(Entry(url: url, base: i.baseRefName, title: "#\(i.number) \(i.title)", mergeMethod: how))
            adding.removeAll { $0 == url }
            if !hasRepo(repo) { repos.append(repo) }   // so Your PRs lists your PRs there too
            if check { await tick() }
        } catch { addFailed("Can't add \(repoName(repo)) #\(url.split(separator: "/").last ?? ""): \(error.localizedDescription)") }
    }

    // Links being looked up on GitHub: the panel shows a row for each.
    private(set) var adding: [String] = [] { didSet { if adding != oldValue { onChange() } } }

    // In the panel, and as a notification for when it's closed.
    private func addFailed(_ why: String) {
        show(Notice(text: why), seconds: 6); notify(Note(kind: .problem, text: why))
    }

    func move(_ url: String, onto e: Entry) { entries = moved(entries, url, onto: e.url); Task { await tick() } }

    // As the panel shows them: by repo, then target branch.
    var groups: [(key: String, items: [Entry])] {
        Dictionary(grouping: entries, by: \.branchKey).map { ($0.key, $0.value) }.sorted { $0.key < $1.key }
    }

    // One place up (-1) or down (+1) among the PRs into the same branch. nil: already at that end.
    func neighbor(_ e: Entry, _ by: Int) -> Entry? {
        let line = entries.filter { $0.branchKey == e.branchKey }
        guard let k = line.firstIndex(where: { $0.url == e.url }), line.indices.contains(k + by) else { return nil }
        return line[k + by]
    }

    func remove(_ e: Entry) { entries.removeAll { $0.url == e.url } }

    // Merge methods each repo allows. A repo we couldn't read is missing: then all are offered.
    private var allowedCache: [String: (methods: [MergeMethod], at: Date)] = [:]
    func allowedMethods(_ repo: String) -> [MergeMethod] { allowedCache[repo.lowercased()]?.methods ?? MergeMethod.allCases }

    // What this PR will merge with: its own choice or the default, unless the repo doesn't allow that.
    func method(_ e: Entry) -> MergeMethod { method(e.mergeMethod, e.repo) }
    private func method(_ own: MergeMethod?, _ repo: String) -> MergeMethod {
        let want = own ?? mergeMethod, allowed = allowedMethods(repo)
        return allowed.contains(want) ? want : allowed[0]
    }

    // What Your PRs offers besides a plain add.
    func otherMethods(_ repo: String) -> [MergeMethod] { allowedMethods(repo).filter { $0 != method(nil, repo) } }

    // The default stores nil, so the PR follows later changes to it.
    func setMethod(_ e: Entry, _ how: MergeMethod) { set(e.url) { $0.mergeMethod = how == mergeMethod ? nil : how } }

    private func loadAllowedMethods(_ repo: String) async {
        if let c = allowedCache[repo.lowercased()], Date().timeIntervalSince(c.at) < 600 { return }
        struct R: Decodable { let squashMergeAllowed, mergeCommitAllowed, rebaseMergeAllowed: Bool }
        let parts = repo.split(separator: "/")
        guard parts.count == 2, let d = try? await gh(["api", "graphql", "-f", "o=\(parts[0])", "-f", "n=\(parts[1])", "-q", ".data.repository",
            "-f", "query=query($o:String!,$n:String!){repository(owner:$o,name:$n){squashMergeAllowed mergeCommitAllowed rebaseMergeAllowed}}"]),
              let r = try? JSONDecoder().decode(R.self, from: d) else { return }
        let methods = [(r.squashMergeAllowed, MergeMethod.squash), (r.mergeCommitAllowed, .merge), (r.rebaseMergeAllowed, .rebase)]
            .filter(\.0).map(\.1)
        if !methods.isEmpty { allowedCache[repo.lowercased()] = (methods, Date()) }
    }

    // GitHub's own merge queue. On a branch that has one, `gh pr merge` only puts the PR in line.
    struct MergeQueue: Codable { var isInMergeQueue = false, isMergeQueueEnabled = false }
    private func mergeQueue(_ url: String) async throws -> MergeQueue {
        try JSONDecoder().decode(MergeQueue.self, from: try await gh(["api", "graphql", "-f", "u=\(url)", "-q", ".data.resource",
            "-f", "query=query($u:URI!){resource(url:$u){... on PullRequest{isInMergeQueue isMergeQueueEnabled}}}"]))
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
        let stuck = why.hasPrefix("blocked: unknown") || why == droppedNote
        let prev = entries.first(where: { $0.url == e.url })
        if stuck, prev?.status == why, prev?.notified != why {
            tell(.blocked, why == droppedNote ? "\(e.title): \(why)" : "Approved and CI passed, but merge is blocked: \(e.title)", e.url)
            set(e.url) { $0.notified = why }
        }
        set(e.url) { $0.status = why; if !stuck { $0.notified = nil } }
    }
    private let droppedNote = "dropped from GitHub's merge queue: push a fix, or remove it and add it again"

    // Retried every check, since many failures are brief (network, a race with another merge). The same one twice
    // in a row won't fix itself (no permission, a rule we don't know), so tell once.
    private func setFailed(_ e: Entry, _ error: Error) {
        let why = "error: \(error.localizedDescription.prefix(160))"
        let prev = entries.first(where: { $0.url == e.url })
        let tellNow = ghProblem == nil && prev?.status == why && prev?.notified != why
        if tellNow { tell(.blocked, "Can't merge \(e.title): \(why.dropFirst(7))", e.url) }
        set(e.url) { $0.status = why; if tellNow { $0.notified = why } }
    }

    // Refresh the dots on every PR, then act on at most one PR per base branch (see pick()).
    // mineMaxAge: the 60s timer refetches my PRs every time; menu opens and clicks reuse a list under 2 min old.
    func tick(mineMaxAge: TimeInterval = 120) async {
        guard !ticking else { return }
        ticking = true; defer { ticking = false }
        await check(mineMaxAge: mineMaxAge)
        // A PR added during that check wasn't looked at: go again now, not in a minute.
        while entries.contains(where: { !asked.contains($0.url) }) { await check(mineMaxAge: 120) }
    }

    private var asked: Set<String> = []   // PRs the current check asked GitHub about

    private func check(mineMaxAge: TimeInterval) async {
        await refreshMine(maxAge: mineMaxAge)
        if autoAdd { await autoAddMine() }
        asked = Set(entries.map(\.url))
        // All queued PRs at once: ~1s total instead of ~1s per PR.
        let fetched = await withTaskGroup(of: (String, PRInfo?).self) { g in
            for e in entries { g.addTask { await (e.url, try? self.view(e.url)) } }
            var r: [String: PRInfo] = [:]
            for await (url, i) in g { r[url] = i }
            return r
        }
        for r in Set(entries.map(\.repo)) { await loadAllowedMethods(r) }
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
                    .compactMap { c in (c.name ?? c.context).map { name in
                        // A branch that requires none: every check counts.
                        required.map { $0.isEmpty || $0.contains(name) } == true ? name : "\(name) (not required)" } }
                $0.ciSince = runs.filter(\.isRunning).compactMap { $0.startedAt.flatMap(iso.date(from:)) }.min()
            }
            // Pauses are all automatic, so lift one once GitHub no longer gives a reason for it.
            if e.paused, required != nil, !decide(i, ci: ci).isPause { set(e.url) { $0.paused = false; $0.status = "queued" } }
        }
        lastChecked = Date(); onChange()
        guard running else { return }
        for (key, group) in Dictionary(grouping: entries.filter { !$0.paused }, by: \.branchKey) {
            let group = group.filter { asked.contains($0.url) }
            // Without the required checks we can't tell pass from fail: don't update, merge or pause here.
            if unknownCI.contains(key) {
                for e in group { set(e.url) { $0.status = "error: couldn't read required checks for \(e.base)" } }
                continue
            }
            // Merged or paused (closed, draft, conflict, failed check, changes requested): every PR, not just the one picked.
            var live: [(e: Entry, i: PRInfo, a: Action)] = []
            let inOrder = keepOrder.contains(key)
            line: for e in group {
                // Keep order: a PR we couldn't read holds its place, so nothing behind it goes first.
                guard let i = infos[e.url] else {
                    set(e.url) { $0.status = "error: gh pr view failed" }
                    if inOrder { break }
                    continue
                }
                switch decide(i, ci: e.ci ?? "unknown") {
                case .done: recordMerge(e, byApp: e.mergeQueueHead != nil)
                case .pause(let why): set(e.url) { $0.paused = true; $0.status = why }; tell(.paused, "Paused \(e.title): \(why)", e.url)
                case let a where e.mergeQueueHead == i.headRefOid:
                    // Already handed to GitHub's merge queue: leave it alone while it's in there. If GitHub dropped it,
                    // don't put the same commit back: it would go round forever.
                    guard let mq = try? await mergeQueue(e.url) else { if inOrder { break line }; continue }
                    if mq.isInMergeQueue { set(e.url) { $0.status = "in GitHub's merge queue" }; continue }
                    live.append((e, i, a == .merge ? .wait(droppedNote) : a))
                case let a: live.append((e, i, a))
                }
            }
            // Any order: a PR that keeps failing goes last, so it can't hold up the ones that would merge.
            if !inOrder { live = live.filter { !$0.e.keepsFailing } + live.filter(\.e.keepsFailing) }
            let k = pick(live.map { ($0.a, ["APPROVED", ""].contains($0.e.review ?? "?"), $0.e.ci ?? "none") }, keepOrder: inOrder)
            for (n, x) in live.enumerated() where n != k {
                if case .wait(let why) = x.a { setWait(x.e, why) }
                else if !x.e.keepsFailing { set(x.e.url) { $0.status = "queued" } }   // its error stays on the row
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
                    let mq = try await mergeQueue(e.url)
                    // That call took a moment too: look again before the one step that can't be undone.
                    guard running, let now = entries.first(where: { $0.url == e.url }) else { continue }
                    if !mq.isInMergeQueue {
                        // --match-head-commit: refuse if someone pushed since we looked.
                        _ = try await gh(["pr", "merge", e.url, "--\(method(now).rawValue)", "--match-head-commit", i.headRefOid])
                    }
                    if mq.isMergeQueueEnabled {
                        set(e.url) { $0.mergeQueueHead = i.headRefOid; $0.status = "in GitHub's merge queue"; $0.notified = nil }
                    } else {
                        recordMerge(e, byApp: true)
                    }
                case .wait(let why):
                    setWait(e, why)
                default: break
                }
            } catch {
                setFailed(e, error)
            }
        }
    }
}

// MARK: - UI

// Borderless panels can't take keys by default; this one needs them for ⌘R, ⌘, and Esc.
final class QueuePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    var onKey: (NSEvent) -> Bool = { _ in false }   // true: handled
    override func sendEvent(_ e: NSEvent) {
        if e.type == .keyDown, onKey(e) { return }
        super.sendEvent(e)
    }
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
    @Published var selected: String?   // the row picked with the arrow keys
    private(set) var settled = false   // open, and done sliding in
    private var topLeft = NSPoint.zero   // fixed while open: the icon shifts when its count changes
    private var isOpen = false   // not panel.isVisible: that stays true while the panel fades out

    override init() {
        super.init()
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        panel = makePanel()
        NSApp.mainMenu = makeMainMenu()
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
            applyTheme()
            guard panel.isVisible else { return }   // hidden: skip the redraw; showPanel catches up
            objectWillChange.send()   // a new height comes back through contentResized
        }
        refreshIcon()
        applyTheme()
    }

    // Covers the panel and the Settings window.
    private func applyTheme() {
        let want = q.theme.appearance
        if NSApp.appearance?.name != want?.name { NSApp.appearance = want }
    }

    func refreshIcon() {
        let alert = q.ghProblem != nil || q.entries.contains(where: \.paused)
        item.button?.image = NSImage(systemSymbolName: alert ? "exclamationmark.triangle" : "arrow.triangle.merge",
                                     accessibilityDescription: "PR Queue")
        item.button?.title = q.entries.isEmpty ? "" : " \(q.entries.count)"
        item.button?.imagePosition = .imageLeading
    }

    // Never shown (no Dock icon, no menu bar), but macOS finds ⌘W, ⌘Q and the text field shortcuts through it.
    private func makeMainMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        menu.addItem(withTitle: "Quit PR Queue", action: #selector(quit), keyEquivalent: "q").target = self
        menu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        menu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        menu.addItem(withTitle: "Cut", action: #selector(NSText.cut), keyEquivalent: "x")
        menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: "Paste", action: #selector(NSText.paste), keyEquivalent: "v")
        menu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a")
        let main = NSMenu(), item = NSMenuItem()
        item.submenu = menu
        main.addItem(item)
        return main
    }

    // MARK: Panel

    private func makePanel() -> QueuePanel {
        let p = QueuePanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isFloatingPanel = true; p.level = .popUpMenu
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Built once, at launch: a view built at open time measured 0×0 (an empty panel), and rebuilding cost ~40 ms.
        let host = NSHostingView(rootView: PanelView(c: self))
        host.sizingOptions = .intrinsicContentSize   // measurable, but only resize(to:) sets the window's size
        p.contentView = host
        p.onKey = { [weak self] in self?.rowKey($0) ?? false }
        // Clicking anywhere else takes key focus away: close, like a menu.
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: p, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hidePanel() }
        }
        return p
    }

    // ↑ ↓ pick a row, Return opens it, ⌫ removes it, ⌘↑ ⌘↓ move it, ⌘Z undoes a removal. (SwiftUI's keyboardShortcut ignores plain arrows here.)
    private func rowKey(_ event: NSEvent) -> Bool {
        let rows = q.groups.flatMap(\.items)
        let k = rows.firstIndex { $0.url == selected }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods == .command, event.charactersIgnoringModifiers == "z" { q.undoRemove(); return true }
        switch (event.specialKey, mods) {
        case (.downArrow, []) where !rows.isEmpty: selected = rows[min((k ?? -1) + 1, rows.count - 1)].url
        case (.upArrow, []) where !rows.isEmpty: selected = rows[max((k ?? rows.count) - 1, 0)].url
        case (.carriageReturn, []), (.enter, []):
            guard let k else { return false }
            open(rows[k].url)
        case (.delete, []):
            guard let k else { return false }
            selected = k + 1 < rows.count ? rows[k + 1].url : k > 0 ? rows[k - 1].url : nil
            q.dismiss(rows[k])
        case (.upArrow, .command), (.downArrow, .command):
            guard let k else { return false }
            if let n = q.neighbor(rows[k], event.specialKey == .upArrow ? -1 : 1) { q.move(rows[k].url, onto: n) }
        default: return false
        }
        return true
    }

    @objc func togglePanel() { isOpen ? hidePanel() : showPanel() }

    // The view doesn't redraw while hidden; this one redraw brings it up to date.
    func showPanel() {
        isOpen = true; selected = nil
        objectWillChange.send()
        placePanel()
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { self.slideIn() }   // once SwiftUI has measured the list
        Task { await q.tick() }   // opening starts a check; it doesn't wait for it
    }

    // Drops out of the icon while fading in.
    private func slideIn() {
        guard isOpen else { return }
        placePanel()
        let end = panel.frame
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { panel.setFrameOrigin(NSPoint(x: end.minX, y: end.minY + 8)) }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(end, display: true)
            lightIcon(true, ctx)
        }, completionHandler: {
            MainActor.assumeIsolated {
                guard self.isOpen, let view = self.panel.contentView else { return }
                self.settled = true
                self.resize(to: view.fittingSize.height)   // the list may have changed size meanwhile
            }
        })
    }

    func hidePanel() {
        guard isOpen else { return }   // orderOut also takes key focus away, which calls this again
        isOpen = false; settled = false
        q.forgetRemoved()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 0
            lightIcon(false, ctx)
        }, completionHandler: {
            MainActor.assumeIsolated { if !self.isOpen { self.panel.orderOut(nil) } }   // may have been reopened mid-fade
        })
    }

    // A pill behind the icon while the panel is open. Not button.highlight(): AppKit clears that on mouse up,
    // and macOS 27 doesn't draw it here even when it's set later.
    private func lightIcon(_ on: Bool, _ ctx: NSAnimationContext) {
        guard let button = item.button else { return }
        ctx.allowsImplicitAnimation = true
        button.wantsLayer = true
        button.layer?.cornerRadius = min(button.bounds.width, button.bounds.height) / 2
        // The menu bar can be dark while the app is light, so use the button's own appearance.
        button.effectiveAppearance.performAsCurrentDrawingAppearance {
            button.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(on ? 0.25 : 0).cgColor
        }
    }

    // Right under the icon, the content's own height, kept on screen.
    private func placePanel() {
        guard let button = item.button, let bw = button.window, let view = panel.contentView else { return }
        let size = view.fittingSize
        let icon = bw.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = (bw.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let x = min(max(icon.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
        topLeft = NSPoint(x: x.rounded(), y: (icon.minY - 6).rounded())
        resize(to: size.height)
    }

    // Called for every frame of a height animation, so the window's edge moves with its content.
    func contentResized(_ height: CGFloat) {
        if settled { resize(to: height) }
    }

    private func resize(to height: CGFloat) {
        let height = height.rounded(.up)
        panel.setFrame(NSRect(x: topLeft.x, y: topLeft.y - height, width: 420, height: height), display: true)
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

    func copyNumber(_ url: String) { copy(URL(string: url)?.lastPathComponent ?? "") }
    func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    // A click on a notification or one of its buttons.
    func noteAction(_ action: String, _ url: String) {
        if action != "remove" { open(url); return }
        if let e = q.entries.first(where: { $0.url == url }) { q.dismiss(e) }
    }

    func togglePause() {
        q.running.toggle()
        if q.running { checkNow() }
    }
    @objc func checkNow() { Task { await q.tick() } }
    // Asked here, not in applicationShouldTerminate: shutting down or updating must never wait for an answer.
    @objc func quit() {
        let n = q.entries.count
        guard q.running, n > 0 else { return NSApp.terminate(nil) }
        hidePanel()
        let a = NSAlert()
        a.messageText = "Quit PR Queue?"
        a.informativeText = "\(n == 1 ? "1 queued PR" : "\(n) queued PRs") won't be updated or merged until you open it again."
        a.addButton(withTitle: "Quit"); a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { NSApp.terminate(nil) }
    }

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
