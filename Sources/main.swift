import AppKit
import UserNotifications

extension NSFont {
    var bold: NSFont { NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask) }
}

// MARK: - gh

struct PRInfo: Decodable {
    struct Check: Decodable {
        let status: String?; let conclusion: String?; let state: String?
        var name: String? = nil, context: String? = nil   // check runs have a name, commit statuses a context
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

    // fail beats pending beats pass.
    func ci(required: Set<String> = []) -> String { ciOf(statusCheckRollup, required: required) }

    var checksPending: Bool {
        statusCheckRollup.contains {
            ($0.status != nil && $0.status != "COMPLETED") || $0.state == "PENDING" || $0.state == "EXPECTED"
        }
    }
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
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "gh", code: Int(p.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: String(decoding: errData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        return data
    }.value
}

// Inside PRQueue.app: real notifications under the app's own name. Run bare (swift run): osascript.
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

// ci = required checks only (pass / pending / fail / none).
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
func ciOf(_ checks: [PRInfo.Check], required: Set<String>) -> String {
    let cs = required.isEmpty ? checks
        : checks.filter { required.contains($0.name ?? $0.context ?? "") }
    let failed: Set<String> = ["FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "ERROR"]
    if cs.contains(where: { failed.contains($0.conclusion ?? $0.state ?? "") }) { return "fail" }
    let seen = Set(cs.compactMap { $0.name ?? $0.context })
    if !required.isSubset(of: seen) { return "pending" }
    if cs.contains(where: { ($0.status != nil && $0.status != "COMPLETED") || $0.state == "PENDING" || $0.state == "EXPECTED" }) {
        return "pending"
    }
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

struct Entry: Codable, Identifiable, Equatable {
    var id: String { url }
    let url: String
    var base: String
    var title: String
    var status = "queued"
    var paused = false
    var review: String?   // optional so queue.json from older builds still loads
    var ci: String?
    var stuckNotified: Bool?   // already told you it's approved, CI passed, and still blocked
}

// Order only matters among PRs into the same branch, so moves swap with those.
// to: -1 up, +1 down, nil to the top.
func moved(_ list: [Entry], _ url: String, _ to: Int?) -> [Entry] {
    var l = list
    guard let base = l.first(where: { $0.url == url })?.base else { return l }
    let same = l.indices.filter { l[$0].base == base }
    guard let pos = same.firstIndex(where: { l[$0].url == url }) else { return l }
    if let to {
        guard same.indices.contains(pos + to) else { return l }
        l.swapAt(same[pos], same[pos + to])
    } else if pos > 0 {
        l.insert(l.remove(at: same[pos]), at: same[0])
    }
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
    private let file: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PRQueue")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("queue.json")
    }()

    init() {
        if let d = try? Data(contentsOf: file) { entries = (try? JSONDecoder().decode([Entry].self, from: d)) ?? [] }
        // Every 60s while anything is queued: approvals, pushes and fixes happen on GitHub and need catching.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in if !self.entries.isEmpty { await self.tick() } }
        }
        Task { await tick() }
    }

    private func save() { try? JSONEncoder().encode(entries).write(to: file) }

    // For browsing: my open PRs everywhere, and every open PR in repos I have PRs in or queued.
    var mine: [PRRef] = []
    var all: [PRRef] = []
    // The one repo the app browses and accepts PRs from. Change it from the menu.
    var repo = UserDefaults.standard.string(forKey: "repo") ?? "DrivetrainAi/tesseract" {
        didSet { UserDefaults.standard.set(repo, forKey: "repo"); mine = []; all = []; onChange() }
    }

    func refreshBrowse() async {
        func list(_ fields: String, _ extra: [String] = []) async -> Data? {
            try? await gh(["pr", "list", "-R", repo, "--state", "open", "--limit", "200", "--json", fields] + extra)
        }
        struct U: Decodable { let url: String }
        guard let d = await list("url,number,title,isDraft,author,baseRefName,reviewDecision,statusCheckRollup"),
              var prs = try? JSONDecoder().decode([PRRef].self, from: d) else { return }
        var required: [String: Set<String>] = [:]
        for base in Set(prs.compactMap(\.baseRefName)) { required[base] = await requiredChecks(base) }
        for k in prs.indices { prs[k].ci = ciOf(prs[k].statusCheckRollup ?? [], required: required[prs[k].baseRefName ?? ""] ?? []) }
        all = prs
        if let m = await list("url", ["--author", "@me"]), let urls = try? JSONDecoder().decode([U].self, from: m) {
            let mineURLs = Set(urls.map(\.url))
            mine = prs.filter { mineURLs.contains($0.url) }
        }
        onChange()
    }

    func addAll(_ urls: [String]) async {
        for u in urls { await add(u, check: false) }
        await tick()
    }

    func add(_ raw: String, check: Bool = true) async {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !entries.contains(where: { $0.url == url }) else { return }
        guard repoOf(url)?.lowercased() == repo.lowercased() else { notify("Not a \(repo) PR: \(url)"); return }
        do {
            let i = try await view(url)
            entries.append(Entry(url: url, base: i.baseRefName, title: "#\(i.number) \(i.title)"))
            if check { await tick() }
        } catch { notify("Can't add \(url): \(error.localizedDescription)") }
    }

    func move(_ e: Entry, _ to: Int?) { entries = moved(entries, e.url, to); Task { await tick() } }

    func remove(_ e: Entry) { entries.removeAll { $0.url == e.url } }
    func retry(_ e: Entry) { set(e.url) { $0.paused = false; $0.status = "queued" }; Task { await tick() } }

    private func set(_ url: String, _ f: (inout Entry) -> Void) {
        if let k = entries.firstIndex(where: { $0.url == url }) { f(&entries[k]) }
    }

    private func view(_ url: String) async throws -> PRInfo {
        try JSONDecoder().decode(PRInfo.self, from: try await gh(["pr", "view", url, "--json",
            "number,title,state,isDraft,baseRefName,headRefOid,mergeStateStatus,statusCheckRollup,reviewDecision"]))
    }

    // Required checks for a branch, from branch protection plus rulesets. Read from the branch, not the PR:
    // gh pr checks --required leaves out a required check while it's still running.
    // Kept 10 minutes: branch settings rarely change, and each lookup is 2 API calls.
    private var requiredCache: [String: (names: Set<String>, at: Date)] = [:]

    private func requiredChecks(_ base: String) async -> Set<String> {
        if let c = requiredCache["\(repo)|\(base)"], Date().timeIntervalSince(c.at) < 600 { return c.names }
        var names: Set<String> = []
        if let d = try? await gh(["api", "repos/\(repo)/branches/\(base)",
                                  "-q", ".protection.required_status_checks.contexts // [] | .[]"]) {
            names.formUnion(String(decoding: d, as: UTF8.self).split(separator: "\n").map(String.init))
        }
        if let d = try? await gh(["api", "repos/\(repo)/rules/branches/\(base)", "-q",
                                  ".[] | select(.type == \"required_status_checks\") | .parameters.required_status_checks[].context"]) {
            names.formUnion(String(decoding: d, as: UTF8.self).split(separator: "\n").map(String.init))
        }
        requiredCache["\(repo)|\(base)"] = (names, Date())
        return names
    }

    private var ticking = false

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
        var infos: [String: PRInfo] = [:]
        var required: [String: Set<String>] = [:]
        for base in Set(entries.map(\.base)) { required[base] = await requiredChecks(base) }
        for e in entries {
            guard let i = try? await view(e.url) else { continue }
            infos[e.url] = i
            let ci = i.ci(required: required[e.base] ?? [])
            // nil = first check after adding; don't announce an approval that was already there.
            if let old = e.review, old != "APPROVED", i.reviewDecision == "APPROVED" { notify("Approved: \(e.title)") }
            set(e.url) { $0.review = i.reviewDecision ?? ""; $0.ci = ci }
            // Pauses are all automatic, so lift one once GitHub no longer gives a reason for it.
            if e.paused, !decide(i, ci: ci).isPause { set(e.url) { $0.paused = false; $0.status = "queued" } }
        }
        guard running else { return }
        for (_, group) in Dictionary(grouping: entries.filter { !$0.paused }, by: \.base) {
            // Merged, closed, conflicts, failed checks: handle on every PR, not just the one picked.
            var live: [(e: Entry, i: PRInfo, a: Action)] = []
            for e in group {
                guard let i = infos[e.url] else { set(e.url) { $0.status = "error: gh pr view failed" }; continue }
                switch decide(i, ci: e.ci ?? i.ci()) {
                case .done: remove(e); notify("Merged \(e.title)")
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
            do {
                switch a {
                case .update:
                    try await gh(["pr", "update-branch", e.url])
                    set(e.url) { $0.status = "updating: waiting for CI on the updated branch" }
                case .merge:
                    // --match-head-commit: refuse if someone pushed since we looked.
                    try await gh(["pr", "merge", e.url, "--squash", "--match-head-commit", i.headRefOid])
                    remove(e); notify("Merged \(e.title)")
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
            // Results land while you look; not while a submenu is open, since a rebuild would close it.
            // Async: a row button's click may be what changed things, and its view gets replaced.
            if menuOpen, submenusOpen == 0, let m = item.menu { DispatchQueue.main.async { self.menuNeedsUpdate(m) } }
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
    private var submenusOpen = 0
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === item.menu else { submenusOpen += 1; return }
        menuOpen = true
        Task { await q.tick() }
        Task { await q.refreshBrowse() }
    }
    func menuDidClose(_ menu: NSMenu) {
        if menu === item.menu { menuOpen = false; submenusOpen = 0 } else { submenusOpen = max(0, submenusOpen - 1) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === item.menu else { return }   // submenus are built with the main menu
        menu.removeAllItems()
        menu.addItem(action("Add PR URL from clipboard", #selector(addFromClipboard)))
        menu.addItem(addPRsItem())
        menu.addItem(.separator())
        if q.entries.isEmpty { menu.addItem(NSMenuItem(title: "Queue empty", action: nil, keyEquivalent: "")) }
        for (base, items) in Dictionary(grouping: q.entries, by: \.base).sorted(by: { $0.key < $1.key }) {
            menu.addItem(NSMenuItem.sectionHeader(title: base))
            for e in items {
                let row = NSMenuItem()
                row.view = rowView(e, up: items.first?.url != e.url, down: items.last?.url != e.url)
                menu.addItem(row)
            }
        }
        menu.addItem(.separator())
        let run = action("Running", #selector(toggle)); run.state = q.running ? .on : .off
        menu.addItem(run)
        let order = action("Keep order", #selector(toggleOrder)); order.state = q.keepOrder ? .on : .off
        order.toolTip = "On: merge PRs in list order. Off: merge whichever approved PR is ready first."
        menu.addItem(order)
        let repoItem = action("Repo: \(q.repo)  (set from clipboard)", #selector(setRepo))
        repoItem.toolTip = "Copy owner/repo or any URL in the repo, then click."
        menu.addItem(repoItem)
        menu.addItem(action("Check now", #selector(checkNow)))
        menu.addItem(action("Quit", #selector(quit)))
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
        let item = NSMenuItem(title: "Add PRs", action: nil, keyEquivalent: "")
        let sub = NSMenu(); sub.delegate = self
        sub.addItem(NSMenuItem.sectionHeader(title: "My PRs"))
        addPRs(q.mine, to: sub)
        let mine = Set(q.mine.map(\.url))
        let others = Dictionary(grouping: q.all.filter { !mine.contains($0.url) }, by: { $0.author?.login ?? "unknown" })
        if !others.isEmpty {
            sub.addItem(.separator())
            sub.addItem(NSMenuItem.sectionHeader(title: "Other engineers"))
        }
        for (login, prs) in others.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
            let name = prs.first?.author?.name.flatMap { $0.isEmpty ? nil : $0 } ?? login
            let person = NSMenuItem(title: "\(name)  (\(prs.count))", action: nil, keyEquivalent: "")
            person.submenu = NSMenu(); person.submenu!.delegate = self
            addPRs(prs, to: person.submenu!)
            sub.addItem(person)
        }
        item.submenu = sub
        return item
    }

    // Queued PRs are ticked and can't be added again; "Add all" skips drafts.
    private func addPRs(_ prs: [PRRef], to sub: NSMenu) {
        let queued = Set(q.entries.map(\.url))
        if prs.isEmpty { sub.addItem(NSMenuItem(title: "None, or still loading", action: nil, keyEquivalent: "")); return }
        for pr in prs {
            let text = short("#\(pr.number) \(pr.title)") + (pr.isDraft ? "  (draft)" : "")
            let m = action(text, #selector(addOne(_:)), pr.url)
            let title = NSMutableAttributedString(attributedString: indicators(review: pr.reviewDecision ?? "", ci: pr.ci))
            title.append(NSAttributedString(string: " " + text))
            m.attributedTitle = title
            if queued.contains(pr.url) { m.state = .on; m.action = nil }
            m.toolTip = pr.title
            sub.addItem(m)
        }
        let addable = prs.filter { !queued.contains($0.url) && !$0.isDraft }.map(\.url)
        if addable.count > 1 {
            let all = action("Add all \(addable.count)", #selector(addAll(_:)))
            all.representedObject = addable
            all.toolTip = "Drafts and PRs already queued are skipped."
            sub.addItem(all)
        }
    }

    // A PR row with inline buttons. Clicks on controls inside a row view don't close the menu,
    // unlike plain menu items, so you can reorder several times in one go.
    private enum Op: Int { case up, down, retry, remove }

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
        label.toolTip = "\(e.title)\n\(e.status)\nReview: \(Self.reviewText[e.review ?? "?"] ?? "unknown") · CI: \(e.ci ?? "unknown")\nClick to open in browser"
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
        if e.paused { buttons.append(button("arrow.clockwise", .retry, "Retry")) }
        if up || down {
            buttons += [button("chevron.up", .up, "Move up", up), button("chevron.down", .down, "Move down", down)]
        }
        buttons.append(button("xmark", .remove, "Remove from queue"))
        return HoverRow(label: label, buttons: buttons)
    }

    @objc func rowButton(_ b: NSButton) {
        guard let url = b.identifier?.rawValue, let e = q.entries.first(where: { $0.url == url }) else { return }
        switch Op(rawValue: b.tag) {
        case .up: q.move(e, -1)
        case .down: q.move(e, 1)
        case .retry: q.retry(e)
        case .remove: q.remove(e)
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
        out.append(dot(Self.reviewColor[review ?? "?"] ?? .tertiaryLabelColor))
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
            out.append(NSAttributedString(string: mark, attributes: [.foregroundColor: color, .font: NSFont.menuFont(ofSize: 0).bold]))
        }
        return out
    }

    private func rowTitle(_ e: Entry) -> NSAttributedString {
        let t = short(e.title, max: nil)
        // ⚠ only when a person has to look: the dot, ✓/✗ and ⏸ cover everything else. Reason is in the hover text.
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
        "pass": ("✓", .systemGreen), "fail": ("✗", .systemRed)]   // pending draws a clock
    static let reviewText = ["APPROVED": "approved", "CHANGES_REQUESTED": "changes requested",
                             "REVIEW_REQUIRED": "review required", "": "no review required"]

    private func dot(_ c: NSColor) -> NSAttributedString {
        NSAttributedString(string: "●", attributes: [.foregroundColor: c])
    }

    private func action(_ title: String, _ sel: Selector, _ url: String? = nil) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        m.target = self; m.representedObject = url
        return m
    }

    @objc func addOne(_ s: NSMenuItem) { if let u = s.representedObject as? String { Task { await q.add(u) } } }
    @objc func addAll(_ s: NSMenuItem) { if let us = s.representedObject as? [String] { Task { await q.addAll(us) } } }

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
}

// MARK: - Entry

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
    assert(urls(moved(q, "c", nil)) == "caxb")   // to top of main: c,a,b
    assert(urls(moved(q, "b", -1)) == "bxac")    // up skips the preprod PR
    assert(urls(moved(q, "a", 1)) == "bxac")
    assert(urls(moved(q, "a", -1)) == "axbc")    // already first
    assert(urls(moved(q, "c", 1)) == "axbc")     // already last
    assert(urls(moved(q, "x", nil)) == "axbc")   // only PR on its branch
    let build = PRInfo.Check(status: "IN_PROGRESS", conclusion: nil, state: nil, name: "Build")
    let title = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil, name: "title")
    let sher = PRInfo.Check(status: "COMPLETED", conclusion: "FAILURE", state: nil, name: "Sherlock")
    let req: Set<String> = ["Build", "title"]
    assert(pr("BLOCKED", checks: [title, sher]).ci(required: req) == "pending")        // Build not started yet
    assert(pr("BLOCKED", checks: [title, build, sher]).ci(required: req) == "pending")
    let built = PRInfo.Check(status: "COMPLETED", conclusion: "SUCCESS", state: nil, name: "Build")
    assert(pr("UNSTABLE", checks: [title, built, sher]).ci(required: req) == "pass")   // non-required fail ignored
    print("selftest ok")
}

if CommandLine.arguments.contains("--selftest") {
    selfTest()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
    let notes = NotificationDelegate()
    if Bundle.main.bundleIdentifier != nil {
        UNUserNotificationCenter.current().delegate = notes
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
    let controller = MainActor.assumeIsolated { MenuController() }
    withExtendedLifetime((controller, notes)) { app.run() }
}
