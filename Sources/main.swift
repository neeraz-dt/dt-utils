import AppKit
import UserNotifications
import ServiceManagement

// MARK: - gh

struct PRInfo: Decodable {
    struct Check: Decodable {
        let status: String?; let conclusion: String?; let state: String?
        var name: String? = nil, context: String? = nil   // check runs have a name, commit statuses a context
        var startedAt: String? = nil, completedAt: String? = nil
        var isRunning: Bool { (status != nil && status != "COMPLETED") || state == "PENDING" || state == "EXPECTED" }
    }
    let number: Int
    let title: String
    let state: String              // OPEN, MERGED, CLOSED
    let isDraft: Bool
    let baseRefName: String
    let headRefOid: String
    let mergeStateStatus: String   // BEHIND, CLEAN, BLOCKED, DIRTY, UNSTABLE, HAS_HOOKS, UNKNOWN, DRAFT
    let statusCheckRollup: [Check]
    let reviewDecision: String?    // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, or empty when no review is required
    struct Review: Decodable { struct Who: Decodable { let login: String }; let author: Who?; let state: String }
    var latestReviews: [Review]? = nil

    func ci(required: Set<String> = []) -> String { ciOf(statusCheckRollup, required: required) }
}

@discardableResult
func gh(_ args: [String]) async throws -> Data {
    try await Task.detached {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["gh"] + args
        // GUI apps don't get the shell PATH.
        p.environment = ProcessInfo.processInfo.environment.merging(
            ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]) { _, new in new }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run()
        // Read stderr alongside stdout (a full stderr pipe would block gh), and kill gh after 120s:
        // a hung gh would otherwise hold the check open and every later check would be skipped.
        let errRead = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = await errRead.value
        p.waitUntilExit(); killer.cancel()
        if p.terminationReason == .uncaughtSignal {
            throw NSError(domain: "gh", code: -1, userInfo: [NSLocalizedDescriptionKey: "gh timed out or was killed: gh \(args.prefix(2).joined(separator: " "))"])
        }
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "gh", code: Int(p.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: String(decoding: errData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        return data
    }.value
}

// Inside PR Queue.app: real notifications under the app's own name. Run bare (swift run): osascript.
func notify(_ text: String) {
    if Bundle.main.bundleIdentifier != nil {
        let c = UNMutableNotificationContent()
        c.title = "PR Queue"; c.body = text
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

// Show banners even though the app counts as "in front" while its menu is open.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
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
    struct Who: Decodable { let login: String; let name: String? }
    let url: String
    let number: Int
    let title: String
    let isDraft: Bool
    let author: Who?
    let baseRefName: String?
    let reviewDecision: String?
    let statusCheckRollup: [PRInfo.Check]?
    var ci: String? = nil   // filled after fetching, from the branch's required checks
}

// "https://github.com/Owner/repo/pull/6800" → "Owner/repo"
func repoOf(_ url: String) -> String? {
    let parts = URL(string: url)?.pathComponents ?? []   // ["/", "Owner", "repo", "pull", "6800"]
    return parts.count >= 3 ? "\(parts[1])/\(parts[2])" : nil
}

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
    notify("Couldn't read the saved \(what). Kept it as \(bad.lastPathComponent); starting empty.")
    return []
}

// .atomic: write a temp file, then rename. A kill mid-write leaves the old file, never half of one.
func saveList<T: Encodable>(_ list: [T], _ file: URL, _ what: String) {
    do { try JSONEncoder().encode(list).write(to: file, options: .atomic) }
    catch { notify("Couldn't save the \(what): \(error.localizedDescription)") }
}

// Order only matters among PRs into the same branch, so moves swap with those. by: -1 up, +1 down.
func moved(_ list: [Entry], _ url: String, _ by: Int) -> [Entry] {
    var l = list
    guard let base = l.first(where: { $0.url == url })?.base else { return l }
    let same = l.indices.filter { l[$0].base == base }
    guard let pos = same.firstIndex(where: { l[$0].url == url }), same.indices.contains(pos + by) else { return l }
    l.swapAt(same[pos], same[pos + by])
    return l
}

@MainActor
final class Queue {
    var onChange: () -> Void = {}
    var entries: [Entry] = [] { didSet { save(); onChange() } }
    var running = true { didSet { onChange() } }
    var keepOrder = UserDefaults.standard.bool(forKey: "keepOrder") {
        didSet { UserDefaults.standard.set(keepOrder, forKey: "keepOrder"); onChange() }
    }
    private static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PRQueue")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private let file = Queue.dir.appendingPathComponent("queue.json")
    private let mergedFile = Queue.dir.appendingPathComponent("merged.json")

    // What was merged while queued, newest last. Kept 30 days.
    var merged: [Merged] = [] { didSet { saveList(merged, mergedFile, "merge history"); onChange() } }

    // Settings → Auto-add my approved PRs. Removing a PR by hand stops it being auto-added again.
    var autoAdd = UserDefaults.standard.bool(forKey: "autoAdd") {
        didSet { UserDefaults.standard.set(autoAdd, forKey: "autoAdd"); onChange() }
    }
    private var dismissed = Set(UserDefaults.standard.stringArray(forKey: "dismissed") ?? []) {
        didSet { UserDefaults.standard.set(Array(dismissed), forKey: "dismissed") }
    }

    init() {
        entries = loadList(file, "queue")
        merged = loadList(mergedFile, "merge history").filter { Date().timeIntervalSince($0.at) < 30 * 86400 }
        // Every 60s while anything is queued (approvals, pushes and fixes happen on GitHub and need catching),
        // or while auto-add is on (it has to notice new approvals).
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in if !self.entries.isEmpty || self.autoAdd { await self.tick() } }
        }
        Task { await tick() }
        Task { await refreshBrowse() }
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in Task { @MainActor in await self.refreshBrowse() } }
    }

    private func save() { saveList(entries, file, "queue") }

    private func recordMerge(_ e: Entry, byApp: Bool) {
        merged.append(Merged(url: e.url, title: e.title, base: e.base, at: Date(), byApp: byApp))
        remove(e); notify("Merged \(e.title)")
    }

    // Removed from the menu by hand: don't auto-add it again.
    func dismiss(_ e: Entry) { dismissed.insert(e.url); remove(e) }

    private func autoAddMine() async {
        struct P: Decodable { let url: String; let isDraft: Bool; let reviewDecision: String? }
        guard let d = try? await gh(["pr", "list", "-R", repo, "--author", "@me", "--state", "open",
                                     "--json", "url,isDraft,reviewDecision"]),
              let prs = try? JSONDecoder().decode([P].self, from: d) else { return }
        let queued = Set(entries.map(\.url))
        for p in prs where p.reviewDecision == "APPROVED" && !p.isDraft && !queued.contains(p.url) && !dismissed.contains(p.url) {
            await add(p.url, check: false)
            if let e = entries.first(where: { $0.url == p.url }) { notify("Auto-added \(e.title)") }
        }
    }

    // For Add PRs: open PRs in the repo (first 200); mine = the ones by login.
    var mine: [PRRef] = []
    var all: [PRRef] = []
    // The one repo the app browses and accepts PRs from. Change it from the menu.
    var repo = UserDefaults.standard.string(forKey: "repo") ?? "DrivetrainAi/tesseract" {
        didSet { UserDefaults.standard.set(repo, forKey: "repo"); mine = []; all = []; browseLoaded = false; onChange() }
    }

    var browseLoaded = false        // false: the Add PRs lists haven't loaded yet ("Loading…", not "None")
    private var browsing = false

    // Called at start, every hour, and on menu open, so the lists are usually ready before you look.
    func refreshBrowse() async {
        guard !browsing else { return }
        browsing = true; defer { browsing = false }
        if login == nil, let d = try? await gh(["api", "user", "-q", ".login"]) {
            login = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // My PRs first, since that's the section used most: ~1.8s for mine vs ~4.7s for all open PRs.
        if let m = await listPRs(["--author", "@me"]) {
            mine = m; browseLoaded = true; onChange()
            mine = await withCI(m); onChange()
        }
        guard let prs = await listPRs([]) else { return }
        all = prs; browseLoaded = true; onChange()
        all = await withCI(prs); onChange()
    }

    private func listPRs(_ extra: [String]) async -> [PRRef]? {
        guard let d = try? await gh(["pr", "list", "-R", repo, "--state", "open", "--limit", "200", "--json",
                                     "url,number,title,isDraft,author,baseRefName,reviewDecision,statusCheckRollup"] + extra)
        else { return nil }
        return try? JSONDecoder().decode([PRRef].self, from: d)
    }

    // CI marks need each target branch's required checks; look up all branches at once.
    private func withCI(_ prs: [PRRef]) async -> [PRRef] {
        let required = await withTaskGroup(of: (String, Set<String>?).self) { g in
            for b in Set(prs.compactMap(\.baseRefName)) { g.addTask { await (b, self.requiredChecks(self.repo, b)) } }
            var r: [String: Set<String>?] = [:]
            for await (b, names) in g { r[b] = names }
            return r
        }
        var prs = prs
        for k in prs.indices {
            if case let req?? = required[prs[k].baseRefName ?? ""] { prs[k].ci = ciOf(prs[k].statusCheckRollup ?? [], required: req) }
        }
        return prs
    }

    func add(_ raw: String, check: Bool = true) async {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !entries.contains(where: { $0.url == url }) else { return }
        guard repoOf(url)?.lowercased() == repo.lowercased() else { notify("Not a \(repo) PR: \(url)"); return }
        dismissed.remove(url)   // added by hand: auto-add may track it again
        do {
            let i = try await view(url)
            entries.append(Entry(url: url, base: i.baseRefName, title: "#\(i.number) \(i.title)"))
            if check { await tick() }
        } catch { notify("Can't add \(url): \(error.localizedDescription)") }
    }

    func move(_ e: Entry, _ by: Int) { entries = moved(entries, e.url, by); Task { await tick() } }

    func remove(_ e: Entry) { entries.removeAll { $0.url == e.url } }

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
            notify("Approved and CI passed, but merge is blocked: \(e.title)")
            set(e.url) { $0.stuckNotified = true }
        }
        set(e.url) { $0.status = why; if !stuck { $0.stuckNotified = nil } }
    }

    // Refresh the dots on every PR, then act on at most one PR per base branch (see pick()).
    func tick() async {
        guard !ticking else { return }
        ticking = true; defer { ticking = false }
        if autoAdd { await autoAddMine() }
        var infos: [String: PRInfo] = [:]
        var unknownCI: Set<String> = []   // branches whose required checks couldn't be read this time
        for e in entries {
            guard let i = try? await view(e.url) else { continue }
            infos[e.url] = i
            // The target branch can change on GitHub, so take it fresh every check.
            let required = await requiredChecks(repoOf(e.url) ?? repo, i.baseRefName)
            let ci = required.map { i.ci(required: $0) } ?? "unknown"
            if required == nil { unknownCI.insert(i.baseRefName) }
            // nil = first check after adding; don't announce an approval that was already there.
            if let old = e.review, old != "APPROVED", i.reviewDecision == "APPROVED" { notify("Approved: \(e.title)") }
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
        for (base, group) in Dictionary(grouping: entries.filter { !$0.paused }, by: \.base) {
            // Without the required checks we can't tell pass from fail: don't update, merge or pause here.
            if unknownCI.contains(base) {
                for e in group { set(e.url) { $0.status = "error: couldn't read required checks for \(base)" } }
                continue
            }
            // Merged or paused (closed, draft, conflict, failed check, changes requested): every PR, not just the one picked.
            var live: [(e: Entry, i: PRInfo, a: Action)] = []
            for e in group {
                guard let i = infos[e.url] else { set(e.url) { $0.status = "error: gh pr view failed" }; continue }
                switch decide(i, ci: e.ci ?? "unknown") {
                case .done: recordMerge(e, byApp: false)
                case .pause(let why): set(e.url) { $0.paused = true; $0.status = why }; notify("Paused \(e.title): \(why)")
                case let a: live.append((e, i, a))
                }
            }
            let k = pick(live.map { ($0.a, ["APPROVED", ""].contains($0.e.review ?? "?"), $0.e.ci ?? "none") },
                         keepOrder: keepOrder)
            for (n, x) in live.enumerated() where n != k {
                if case .wait(let why) = x.a { setWait(x.e, why) } else { set(x.e.url) { $0.status = "queued" } }
            }
            guard let k else { continue }
            let (e, i, a) = live[k]
            // Earlier gh calls in this check took seconds; you may have removed this PR or turned Running off.
            guard running, let now = entries.first(where: { $0.url == e.url }), !now.paused, now.base == e.base else { continue }
            do {
                switch a {
                case .update:
                    try await gh(["pr", "update-branch", e.url])
                    set(e.url) { $0.status = "updating: waiting for CI on the updated branch" }
                case .merge:
                    // --match-head-commit: refuse if someone pushed since we looked.
                    try await gh(["pr", "merge", e.url, "--squash", "--match-head-commit", i.headRefOid])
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

// Menu row that highlights and shows its buttons only while the mouse is over it.
final class HoverRow: NSView {
    private let buttons: NSStackView
    private let highlight = NSBox()

    init(label: NSView, buttons: [NSView]) {
        self.buttons = NSStackView(views: buttons)
        super.init(frame: NSRect(x: 0, y: 0, width: 470, height: 30))
        highlight.boxType = .custom; highlight.borderWidth = 0; highlight.cornerRadius = 5
        highlight.fillColor = .quaternaryLabelColor; highlight.isHidden = true
        self.buttons.spacing = 10; self.buttons.isHidden = true
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, self.buttons])   // hidden buttons leave the layout; the title takes the space
        for v in [highlight, row] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            highlight.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            highlight.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            highlight.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            highlight.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) { setHover(true) }
    override func mouseExited(with event: NSEvent) { setHover(false) }
    private func setHover(_ on: Bool) { highlight.isHidden = !on; buttons.isHidden = !on }
}

@MainActor
final class MenuController: NSObject, NSMenuDelegate {
    let q = Queue()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    override init() {
        super.init()
        item.menu = NSMenu()
        item.menu!.delegate = self
        q.onChange = { [weak self] in
            guard let self else { return }
            refreshIcon()
            // Results land while you look, submenus included: render() edits menus in place.
            // Async: a row button's click may be what changed things, and its view gets replaced.
            if menuOpen { DispatchQueue.main.async { self.render() } }
        }
        refreshIcon()
    }

    func refreshIcon() {
        let symbol = q.entries.contains(where: \.paused) ? "exclamationmark.triangle" : "arrow.triangle.merge"
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "PR Queue")
        item.button?.title = q.entries.isEmpty ? "" : " \(q.entries.count)"
        item.button?.imagePosition = .imageLeading
    }

    // Rebuilt every time it opens, so it always shows current state.
    // Opening the menu starts a check; it doesn't wait for it.
    private var menuOpen = false
    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        Task { await q.tick() }
        Task { await q.refreshBrowse() }
    }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }
    func menuNeedsUpdate(_ menu: NSMenu) { render() }

    // Items that own a submenu are created once and kept, so an open submenu stays open while its
    // contents change. Everything else is rebuilt each render.
    private var stableItems: [String: NSMenuItem] = [:]
    private func stable(_ key: String, _ title: String) -> NSMenuItem {
        let it = stableItems[key] ?? {
            let n = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            n.submenu = NSMenu()
            stableItems[key] = n
            return n
        }()
        if it.title != title { it.title = title }
        return it
    }

    // Makes menu.items equal want, leaving items already in place untouched.
    private func sync(_ menu: NSMenu, _ want: [NSMenuItem]) {
        for (i, it) in want.enumerated() {
            if i < menu.items.count, menu.items[i] === it { continue }
            it.menu?.removeItem(it)
            if i < menu.items.count { menu.removeItem(at: i) }
            menu.insertItem(it, at: i)
        }
        while menu.items.count > want.count { menu.removeItem(at: menu.items.count - 1) }
    }

    private func render() {
        guard let menu = item.menu else { return }
        var want = [action("Add PR URL from clipboard", #selector(addFromClipboard)), addPRsItem(), .separator()]
        if q.entries.isEmpty { want.append(NSMenuItem(title: "Queue empty", action: nil, keyEquivalent: "")) }
        for (base, items) in Dictionary(grouping: q.entries, by: \.base).sorted(by: { $0.key < $1.key }) {
            want.append(.sectionHeader(title: base))
            for e in items {
                let row = NSMenuItem()
                row.view = rowView(e, up: items.first?.url != e.url, down: items.last?.url != e.url)
                want.append(row)
            }
        }
        let today = q.merged.filter { Calendar.current.isDateInToday($0.at) }
        if !today.isEmpty {
            want.append(.separator())
            let m = stable("merged", "Merged today (\(today.count))")
            m.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [.systemGreen]))
            let hm = DateFormatter(); hm.timeStyle = .short
            sync(m.submenu!, today.reversed().map { r in
                let it = action("\(short(r.title))  — \(hm.string(from: r.at))\(r.byApp ? "" : ", on GitHub")", #selector(openURL(_:)), r.url)
                it.toolTip = "\(r.title)\nInto \(r.base). \(r.byApp ? "Merged by PR Queue." : "Merged on GitHub while queued.")"
                return it
            })
            want.append(m)
        }
        want.append(.separator())

        // Grey status line: who gh acts as, and when GitHub was last checked.
        let ago = q.lastChecked.map { Date().timeIntervalSince($0) < 5 ? "just now"
            : RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date()) } ?? "not yet"
        want.append(greyLine("\(q.login ?? "gh") · checked \(ago)\(q.running ? "" : " · paused")"))

        // Everything else lives under Settings, so the main menu is just PRs.
        let settings = stable("settings", "Settings")
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        var sub: [NSMenuItem] = []
        let refresh = action("Refresh", #selector(checkNow)); refresh.keyEquivalent = "r"
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        sub += [refresh, .separator()]
        let run = action("Running", #selector(toggle)); run.state = q.running ? .on : .off
        run.toolTip = "Off: keep checking and showing status, but don't update or merge anything."
        let order = action("Keep order", #selector(toggleOrder)); order.state = q.keepOrder ? .on : .off
        order.toolTip = "On: merge PRs in list order. Off: merge whichever approved PR is ready first."
        let auto = action("Auto-add my approved PRs", #selector(toggleAutoAdd)); auto.state = q.autoAdd ? .on : .off
        auto.toolTip = "Adds your open, approved, non-draft PRs in the repo. A PR you remove by hand isn't added again."
        sub += [run, order, auto]
        if Bundle.main.bundleIdentifier != nil {
            let login = action("Start at login", #selector(toggleLogin))
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
            sub.append(login)
        }
        let repoItem = action("Repo: \(q.repo)", #selector(setRepo))
        repoItem.toolTip = "To change: copy owner/repo or any URL in the repo, then click."
        sub += [.separator(), repoItem, .separator()]
        let about = action("About PR Queue", #selector(showAbout))
        about.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        let quit = action("Quit PR Queue", #selector(quit)); quit.keyEquivalent = "q"
        sub += [about, quit]
        sync(settings.submenu!, sub)
        want.append(settings)
        sync(menu, want)
    }

    // Drops the "ENG-123(fix): " prefix. max: cut plain menu items, which would otherwise widen the menu;
    // queue rows pass nil and let the row cut the title at its edge.
    private func short(_ title: String, max: Int? = 60) -> String {
        let t = title.replacingOccurrences(of: #"^(#\d+) [A-Z]+-\d+\([a-z]+\): "#, with: "$1 ", options: .regularExpression)
        guard let max, t.count > max else { return t }
        return t.prefix(max - 1) + "…"
    }

    // "Add PRs ▸": my PRs first, then every other engineer as their own submenu.
    private func addPRsItem() -> NSMenuItem {
        let add = stable("add", "Add PRs")
        var want = [NSMenuItem.sectionHeader(title: "My PRs")] + prItems(q.mine)
        let mine = Set(q.mine.map(\.url))
        let others = Dictionary(grouping: q.all.filter { !mine.contains($0.url) }, by: { $0.author?.login ?? "unknown" })
        if !others.isEmpty { want += [.separator(), .sectionHeader(title: "Other engineers")] }
        for (login, prs) in others.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
            let name = prs.first?.author?.name.flatMap { $0.isEmpty ? nil : $0 } ?? login
            let person = stable("eng:\(login)", "\(name)  (\(prs.count))")
            sync(person.submenu!, prItems(prs))
            want.append(person)
        }
        sync(add.submenu!, want)
        return add
    }

    // Queued PRs are ticked and can't be added again. One PR per click, on purpose: no bulk add.
    private func prItems(_ prs: [PRRef]) -> [NSMenuItem] {
        let queued = Set(q.entries.map(\.url))
        if prs.isEmpty { return [NSMenuItem(title: q.browseLoaded ? "None" : "Loading…", action: nil, keyEquivalent: "")] }
        return prs.map { pr in
            let text = short("#\(pr.number) \(pr.title)") + (pr.isDraft ? "  (draft)" : "")
            let m = action(text, #selector(addOne(_:)), pr.url)
            let title = NSMutableAttributedString(attributedString: indicators(review: pr.reviewDecision ?? "", ci: pr.ci))
            title.append(NSAttributedString(string: " " + text))
            m.attributedTitle = title
            if queued.contains(pr.url) { m.state = .on; m.action = nil }
            m.toolTip = pr.title
            return m
        }
    }

    // A PR row with inline buttons. Clicks on controls inside a row view don't close the menu,
    // unlike plain menu items, so you can reorder several times in one go.
    private enum Op: Int { case up, down, remove }

    private func rowView(_ e: Entry, up: Bool, down: Bool) -> NSView {
        // One line, cut with "…". Styled text carries its own wrapping, so set it on the text too.
        let title = NSMutableAttributedString(attributedString: rowTitle(e))
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        title.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: title.length))
        let label = NSTextField(labelWithAttributedString: title)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.usesSingleLineMode = true
        label.cell?.wraps = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.toolTip = hoverText(e)
        label.identifier = .init(e.url)
        label.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openLabel(_:))))

        func button(_ symbol: String, _ op: Op, _ tip: String, _ on: Bool = true) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!,
                             target: self, action: #selector(rowButton(_:)))
            b.isBordered = false; b.toolTip = tip; b.tag = op.rawValue; b.isEnabled = on
            b.identifier = .init(e.url)
            return b
        }
        var buttons: [NSView] = []
        if up || down {
            buttons += [button("chevron.up", .up, "Move up", up), button("chevron.down", .down, "Move down", down)]
        }
        buttons.append(button("xmark", .remove, "Remove from queue"))
        return HoverRow(label: label, buttons: buttons)
    }

    // Title, status, who approved, how long CI has run, and which checks failed.
    private func hoverText(_ e: Entry) -> String {
        var lines = [e.title, e.status]
        if let a = e.approvers, !a.isEmpty { lines.append("Approved by \(a.joined(separator: ", "))") }
        else { lines.append("Review: \(Self.reviewText[e.review ?? "?"] ?? "unknown")") }
        switch e.ci {
        case "pending":
            let mins = e.ciSince.map { " for \(Int(Date().timeIntervalSince($0) / 60)) min" } ?? ""
            lines.append("CI: running\(mins)")
        case "pass": lines.append("CI: required checks passed")
        case "fail": lines.append("CI: a required check failed")
        default: lines.append("CI: unknown")
        }
        if let f = e.failedChecks, !f.isEmpty { lines.append("Failed: \(f.joined(separator: ", "))") }
        lines.append("Click to open in browser")
        return lines.joined(separator: "\n")
    }

    @objc func rowButton(_ b: NSButton) {
        guard let url = b.identifier?.rawValue, let e = q.entries.first(where: { $0.url == url }) else { return }
        switch Op(rawValue: b.tag) {
        case .up: q.move(e, -1)
        case .down: q.move(e, 1)
        case .remove: q.dismiss(e)
        case nil: break
        }
    }

    @objc func openLabel(_ g: NSClickGestureRecognizer) {
        if let u = g.view?.identifier?.rawValue, let url = URL(string: u) {
            item.menu?.cancelTracking()
            NSWorkspace.shared.open(url)
        }
    }

    // Approval dot + CI mark, the same in queue rows and the Add PRs lists.
    private func indicators(review: String?, ci: String?) -> NSAttributedString {
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: "●", attributes: [.foregroundColor: Self.reviewColor[review ?? "?"] ?? .tertiaryLabelColor]))
        out.append(NSAttributedString(string: " "))
        if ci == "pending" {
            // A clock, not "…", which reads like a cut-off title.
            let img = NSImage(systemSymbolName: "clock", accessibilityDescription: "CI running")!
                .withSymbolConfiguration(.init(pointSize: NSFont.systemFontSize, weight: .bold)
                    .applying(.init(paletteColors: [.systemYellow])))!
            let clock = NSTextAttachment(); clock.image = img
            clock.bounds = NSRect(x: 0, y: -2, width: img.size.width, height: img.size.height)
            out.append(NSAttributedString(attachment: clock))
        } else {
            let (mark, color) = Self.ciMark[ci ?? "?"] ?? ("–", .tertiaryLabelColor)
            out.append(NSAttributedString(string: mark, attributes: [.foregroundColor: color, .font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)]))
        }
        return out
    }

    private func rowTitle(_ e: Entry) -> NSAttributedString {
        let t = short(e.title, max: nil)
        // ⚠ only when a person has to look: the dot, CI mark and ⏸ cover everything else. Reason is in the hover text.
        let needsLook = ["conflict", "draft", "closed", "error", "blocked: unknown"].contains { e.status.hasPrefix($0) }
        let out = NSMutableAttributedString()
        out.append(indicators(review: e.review, ci: e.ci))
        out.append(NSAttributedString(string: " "))
        // ⚠ before the title, so a long title can't push it out of view.
        if needsLook { out.append(NSAttributedString(string: "⚠ ", attributes: [.foregroundColor: NSColor.systemYellow])) }
        out.append(NSAttributedString(string: (e.paused ? "⏸ " : "") + t))
        return out
    }

    // Dot = approval. Grey = not fetched yet.
    static let reviewColor: [String: NSColor] = [
        "APPROVED": .systemGreen, "CHANGES_REQUESTED": .systemRed, "REVIEW_REQUIRED": .systemYellow, "": .systemGreen]
    // Required CI: ✓ passed, ✗ failed, clock running, – none / not fetched yet.
    static let ciMark: [String: (String, NSColor)] = [
        "pass": ("✓", .systemGreen), "fail": ("✗", .systemRed)]
    static let reviewText = ["APPROVED": "approved", "CHANGES_REQUESTED": "changes requested",
                             "REVIEW_REQUIRED": "review required", "": "no review required"]

    private func action(_ title: String, _ sel: Selector, _ url: String? = nil) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        m.target = self; m.representedObject = url
        return m
    }

    @objc func addOne(_ s: NSMenuItem) { if let u = s.representedObject as? String { Task { await q.add(u) } } }

    @objc func addFromClipboard() {
        guard let s = NSPasteboard.general.string(forType: .string) else { return }
        Task { await q.add(s) }
    }
    @objc func toggle() { q.running.toggle(); if q.running { checkNow() } }
    // Accepts "Owner/repo" or any github.com URL inside the repo.
    @objc func setRepo() {
        guard let raw = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return }
        let r = raw.contains("github.com") ? repoOf(raw) : raw
        guard let r, r.split(separator: "/").count == 2, !r.contains(" ") else { notify("Clipboard isn't owner/repo: \(raw)"); return }
        q.repo = r
        Task { await q.refreshBrowse() }
    }

    @objc func toggleOrder() { q.keepOrder.toggle(); checkNow() }
    @objc func checkNow() { Task { await q.tick() } }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func toggleAutoAdd() { q.autoAdd.toggle(); if q.autoAdd { checkNow() } }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { notify("Couldn't change Start at login: \(error.localizedDescription)") }
    }
    @objc func openURL(_ s: NSMenuItem) {
        if let u = s.representedObject as? String, let url = URL(string: u) { NSWorkspace.shared.open(url) }
    }

    private func greyLine(_ text: String) -> NSMenuItem {
        let m = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        m.attributedTitle = NSAttributedString(string: text, attributes: [
            .foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)])
        return m
    }
    @objc func showAbout() {
        NSApp.activate(ignoringOtherApps: true)   // a menu bar app must come forward for the panel to show
        NSApp.orderFrontStandardAboutPanel(options: [.credits: NSAttributedString(
            string: "Keeps queued PRs up to date and merges them.\nUses the gh CLI and your gh login.")])
    }
}

// MARK: - Self-test and main

func selfTest() {
    func pr(_ s: String, state: String = "OPEN", checks: [PRInfo.Check] = [], review: String? = nil) -> PRInfo {
        PRInfo(number: 1, title: "t", state: state, isDraft: false, baseRefName: "main",
               headRefOid: "x", mergeStateStatus: s, statusCheckRollup: checks, reviewDecision: review)
    }
    let running = PRInfo.Check(status: "IN_PROGRESS", conclusion: nil, state: nil)
    let failed = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil)
    assert(decide(pr("BEHIND"), ci: "pass") == .update)
    assert(decide(pr("CLEAN"), ci: "pass") == .merge)
    assert(decide(pr("UNSTABLE"), ci: "pass") == .merge)
    assert(decide(pr("BLOCKED"), ci: "pending") == .wait("CI running"))
    assert(decide(pr("BLOCKED", review: "REVIEW_REQUIRED"), ci: "pass") == .wait("review: waiting for approval"))
    assert(decide(pr("BLOCKED", review: "REVIEW_REQUIRED"), ci: "fail") == .pause("blocked: a required check failed"))
    assert(decide(pr("BLOCKED", review: "CHANGES_REQUESTED"), ci: "pending") == .pause("blocked: changes requested"))
    assert(decide(pr("BLOCKED", review: "APPROVED"), ci: "pass") == .wait("blocked: unknown reason, check GitHub"))
    assert(decide(pr("DIRTY"), ci: "pass") == .pause("conflict"))
    assert(decide(pr("CLEAN", state: "MERGED"), ci: "pass") == .done)
    assert(decide(pr("UNKNOWN"), ci: "pass") == .wait("waiting: GitHub state UNKNOWN"))
    let ok = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil)
    assert(pr("CLEAN").ci() == "none")
    assert(pr("CLEAN", checks: [ok]).ci() == "pass")
    assert(pr("BLOCKED", checks: [ok, running]).ci() == "pending")
    assert(pr("BLOCKED", checks: [running, failed]).ci() == "fail")
    let review = Action.wait("review: waiting for approval"), ciRun = Action.wait("CI running")
    // Any order: a PR waiting for review doesn't hold up the approved one behind it.
    assert(pick([(.update, false, "pass"), (.update, true, "pass")], keepOrder: false) == 1)
    assert(pick([(.update, false, "pass"), (.update, true, "pass")], keepOrder: true) == 0)
    // Mergeable wins over anything.
    assert(pick([(.update, true, "pass"), (.merge, true, "pass")], keepOrder: false) == 1)
    // One in flight: don't update a second PR while an approved one runs CI.
    assert(pick([(ciRun, true, "pending"), (.update, true, "pass")], keepOrder: false) == nil)
    // An unapproved PR running CI (author pushed) isn't in flight.
    assert(pick([(ciRun, false, "pending"), (.update, true, "pass")], keepOrder: false) == 1)
    // Don't update a PR whose required CI failed, or when nothing is approved.
    assert(pick([(.update, true, "fail"), (review, false, "pass")], keepOrder: false) == nil)
    assert(pick([], keepOrder: true) == nil)
    assert(repoOf("https://github.com/DrivetrainAi/tesseract/pull/6800") == "DrivetrainAi/tesseract")
    let q = [("a", "main"), ("x", "pre"), ("b", "main"), ("c", "main")].map { Entry(url: $0.0, base: $0.1, title: $0.0) }
    func urls(_ l: [Entry]) -> String { l.map(\.url).joined() }
    assert(urls(moved(q, "b", -1)) == "bxac")    // up skips the preprod PR
    assert(urls(moved(q, "a", 1)) == "bxac")
    assert(urls(moved(q, "a", -1)) == "axbc")    // already first
    assert(urls(moved(q, "c", 1)) == "axbc")     // already last
    assert(urls(moved(q, "x", 1)) == "axbc")     // only PR on its branch
    let build = PRInfo.Check(status: "IN_PROGRESS", conclusion: nil, state: nil, name: "Build")
    let title = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil, name: "title")
    let sher = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil, name: "Sherlock")
    let req: Set<String> = ["Build", "title"]
    assert(pr("BLOCKED", checks: [title, sher]).ci(required: req) == "pending")        // Build not started yet
    assert(pr("BLOCKED", checks: [title, build, sher]).ci(required: req) == "pending")
    let built = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil, name: "Build")
    assert(pr("UNSTABLE", checks: [title, built, sher]).ci(required: req) == "pass")   // non-required fail ignored
    // Latest run wins: an old failed validate_title followed by a passing rerun is a pass.
    let oldFail = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil, name: "title", startedAt: "2026-11-20T07:00:00Z")
    let newPass = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil, name: "title", startedAt: "2026-11-22T17:00:00Z")
    assert(ciOf([oldFail, newPass], required: ["title"]) == "pass")
    assert(ciOf([newPass, oldFail], required: ["title"]) == "pass")   // order in the list doesn't matter
    let newFail = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil, name: "title", startedAt: "2026-11-23T08:00:00Z")
    assert(ciOf([oldFail, newPass, newFail], required: ["title"]) == "fail")
    print("selftest ok")
}

if CommandLine.arguments.contains("--selftest") {
    selfTest()
} else {
    // One copy only: two would each write their own version of queue.json, and the last write would win.
    if let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
        exit(0)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // no Dock icon when run bare; the app bundle gets this from LSUIElement
    let notes = NotificationDelegate()
    if Bundle.main.bundleIdentifier != nil {
        UNUserNotificationCenter.current().delegate = notes
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
    let controller = MainActor.assumeIsolated { MenuController() }
    withExtendedLifetime((controller, notes)) { app.run() }
}
