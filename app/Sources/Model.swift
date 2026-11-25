import AppKit
import Foundation
import Network
import ServiceManagement
import UserNotifications

struct Ticket: Identifiable, Decodable {
    let identifier, title, url, createdAt: String
    let completedAt: String?
    let state: State
    let labels: Labels
    struct State: Decodable { let name, type: String }
    struct Labels: Decodable { let nodes: [L] }
    struct L: Decodable { let name: String }
    var id: String { identifier }

    enum Group: Int, CaseIterable { case new, progress, waiting, done }
    var group: Group {
        if state.type == "completed" { return .done }
        if state.name.range(of: "Verification|Handover|Handed Over", options: .regularExpression) != nil { return .waiting }
        return state.type == "started" ? .progress : .new
    }
    // Open states on-call ignores. `canceled` is a backstop; the open query already drops it.
    var hidden: Bool {
        state.type == "canceled" || state.name.range(of: "Duplicate|Parked|Backlog|Future", options: .regularExpression) != nil
    }
    // The /oncall-critical skill adds this label to every ticket it looks at, commented or not.
    var botLooked: Bool { labels.nodes.contains { $0.name == "tess-oncall-bot" } }

    // "T680 – Board ARR …" → tenant "T680", short "Board ARR …"
    private static let prefix = try! NSRegularExpression(pattern: #"^\s*T?\s*:?\s*([0-9]{3,4})\b\s*[-–:]?\s*"#)
    private var prefixMatch: NSTextCheckingResult? {
        Self.prefix.firstMatch(in: title, range: NSRange(title.startIndex..., in: title))
    }
    var tenant: String? { prefixMatch.flatMap { Range($0.range(at: 1), in: title) }.map { "T" + title[$0] } }
    var short: String { prefixMatch.flatMap { Range($0.range, in: title) }.map { String(title[$0.upperBound...]) } ?? title }

    private static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    private static let isoPlain = ISO8601DateFormatter()
    private static func date(_ s: String) -> Date? { iso.date(from: s) ?? isoPlain.date(from: s) }
    var created: Date { Self.date(createdAt) ?? Date() }   // unparseable → treat as new rather than drop it
    var completed: Date? { completedAt.flatMap(Self.date) }
    var age: String { let d = Int(Date().timeIntervalSince(created) / 86400); return d < 1 ? "today" : "\(d)d" }
    var details: String { "\(id) · \(state.name) · created \(age)\(botLooked ? " · bot looked at it" : "")" }
}

@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    @Published var tickets: [Ticket] = []
    @Published var viewer = ""
    // Two kinds of error: the poll's own (replaced by each poll), and ones from something you
    // clicked (kept until dismissed or the next action succeeds) — so a poll can't wipe the latter.
    @Published var fetchError: String?
    @Published var actionError: String?
    @Published var updated: Date?
    @Published var running: Set<String> = []
    @Published var offline = false
    @Published var reminders: [String: Date] = [:]   // ticket → when its reminder fires
    @Published var notificationsOff = false
    @Published var creds: Creds?
    @Published var clientID = UserDefaults.standard.string(forKey: "clientID") ?? "" {
        didSet { UserDefaults.standard.set(clientID, forKey: "clientID") }
    }

    // New tickets already seen. The first run only records them, so existing ones don't all fire.
    private var seen = Set(UserDefaults.standard.stringArray(forKey: "seen") ?? [])
    private var baselined = UserDefaults.standard.bool(forKey: "baselined")
    // Ticket → Ghostty terminal id of the session we started ("" if unknown).
    @Published var started = UserDefaults.standard.dictionary(forKey: "started") as? [String: String] ?? [:]
    private let net = NWPathMonitor()
    private var timer: Timer?
    private var refreshing = false

    init() {
        let (c, e) = Keychain.load()
        creds = c
        fetchError = e
    }

    func begin() {
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in Task { @MainActor in await Store.shared.refresh() } }
        // Network back → refresh. Offline → Wi-Fi-slash icon and no fetch error.
        net.pathUpdateHandler = { path in
            Task { @MainActor in
                let s = Store.shared, off = path.status != .satisfied
                let back = s.offline && !off
                s.offline = off
                if off { s.fetchError = nil }
                if back { await s.refresh() }
            }
        }
        net.start(queue: .main)
        // Wake from sleep → refresh once the network has had a moment.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in try? await Task.sleep(nanoseconds: 5_000_000_000); await Store.shared.refresh() }
        }
        checkNotifications()
        Task { await refresh() }
    }

    // MARK: notifications and reminders

    /// Posts; on failure shows the error and calls `onFail` (e.g. so a ticket is announced again next poll).
    static func post(_ r: UNNotificationRequest, onFail: (@MainActor () -> Void)? = nil, onSuccess: (@MainActor () -> Void)? = nil) {
        let rid = r.identifier
        UNUserNotificationCenter.current().add(r) { err in
            if let err { NSLog("oncall-critical: notification \(rid) failed: \(err)") }
            let msg = err?.localizedDescription
            Task { @MainActor in
                if let msg { Store.shared.actionError = "Notification failed: \(msg)"; onFail?() } else { onSuccess?() }
            }
        }
    }

    // Reminders are ordinary scheduled notifications ("remind-ENG-X"); macOS keeps them across restarts.
    // The fire time rides in userInfo: an interval trigger's nextTriggerDate() is "now + interval", so it drifts.
    func remind(id: String, title: String, url: String, in seconds: TimeInterval) {
        let at = Date().addingTimeInterval(max(1, seconds))
        let c = UNMutableNotificationContent()
        c.title = "Reminder: \(id)"
        c.body = title
        c.sound = .default
        c.categoryIdentifier = "TICKET"
        c.userInfo = ["id": id, "url": url, "title": title, "at": at.timeIntervalSince1970]
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        Self.post(UNNotificationRequest(identifier: "remind-\(id)", content: c, trigger: trigger),
                  onSuccess: { Store.shared.reminders[id] = at })
    }

    func cancelReminder(_ id: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["remind-\(id)"])
        reminders[id] = nil
    }

    func loadReminders() {
        UNUserNotificationCenter.current().getPendingNotificationRequests { reqs in
            let r = Dictionary(reqs.compactMap { q -> (String, Date)? in
                guard q.identifier.hasPrefix("remind-"), let at = q.content.userInfo["at"] as? Double else { return nil }
                return (String(q.identifier.dropFirst(7)), Date(timeIntervalSince1970: at))
            }, uniquingKeysWith: { a, _ in a })
            Task { @MainActor in if Store.shared.reminders != r { Store.shared.reminders = r } }
        }
    }

    /// Seconds until 9:00 tomorrow, worked out when clicked.
    static func untilTomorrowMorning() -> TimeInterval {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
        return cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)!.timeIntervalSinceNow
    }

    // Off = permission denied, or allowed with alert style None (no banner either way).
    func checkNotifications() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let off = s.authorizationStatus == .denied || s.alertStyle == .none
            Task { @MainActor in
                let st = Store.shared
                if st.notificationsOff != off { st.notificationsOff = off }
                if !off, st.actionError?.hasPrefix("Notification") == true { st.actionError = nil }
            }
        }
    }

    func testNotification() {
        let c = UNMutableNotificationContent()
        c.title = "Critical: ENG-0 (test)"
        c.body = "On-call Critical notifications work. New Critical tickets look like this."
        c.sound = .default
        Self.post(UNNotificationRequest(identifier: "test-\(Date().timeIntervalSince1970)", content: c, trigger: nil))
        checkNotifications()
    }

    // MARK: polling

    func group(_ g: Ticket.Group) -> [Ticket] { tickets.filter { $0.group == g } }

    func refresh(retried: Bool = false) async {
        guard var cr = creds, !refreshing else { return }   // menu open + timer can overlap
        refreshing = true
        defer { refreshing = false }
        do {
            if cr.kind == "oauth", let exp = cr.expiry, exp < Date().addingTimeInterval(120) {
                let fresh = try await LinearAuth.refresh(cr, clientID: clientID)
                guard creds?.token == cr.token else { return }   // logged out or changed meanwhile
                cr = fresh; setCreds(cr)
            }
            let (v, all) = try await LinearAPI.fetch(cr)
            guard creds?.token == cr.token else { return }
            viewer = v
            tickets = all.filter { t in
                guard !t.hidden else { return false }
                if let c = t.completed { return Date().timeIntervalSince(c) <= 7 * 86400 }
                return Date().timeIntervalSince(t.created) <= Double(LinearAPI.days) * 86400
            }.sorted { ($0.group.rawValue, $1.created) < ($1.group.rawValue, $0.created) }
            let now = Sessions.running(tickets.map(\.id))
            if now != running { running = now }
            loadReminders()   // drops ones that already fired
            fetchError = nil
            updated = Date()
            notifyNew()
        } catch is Unauthorized {
            guard creds?.token == cr.token else { return }
            guard cr.kind == "oauth", cr.refresh != nil, !retried else { return expired() }
            do {
                let fresh = try await LinearAuth.refresh(cr, clientID: clientID)
                guard creds?.token == cr.token else { return }
                setCreds(fresh)
                refreshing = false
                await refresh(retried: true)   // once; a second 401 logs out
            } catch is Unauthorized {
                expired()
            } catch {
                fetchError = "Couldn't refresh the Linear login: \(error.localizedDescription). Will retry."
            }
        } catch {
            if !offline { fetchError = error.localizedDescription }
        }
    }

    private func expired() {
        setCreds(nil)
        tickets = []
        fetchError = "Linear login expired. Log in again."
    }

    // Only tickets still in New are announced; one assigned to you already In Progress isn't.
    private func notifyNew() {
        let handled = Self.processedBySkill()
        for t in group(.new) where !seen.contains(t.id) {
            seen.insert(t.id)
            guard baselined, !handled.contains(t.id) else { continue }
            let c = UNMutableNotificationContent()
            c.title = "Critical: \(t.id)"
            c.body = t.title
            c.sound = .default
            c.categoryIdentifier = "TICKET"
            c.userInfo = ["id": t.id, "url": t.url, "title": t.title]
            let id = t.id
            Self.post(UNNotificationRequest(identifier: id, content: c, trigger: nil), onFail: {
                Store.shared.seen.remove(id)   // announce again next poll
                Store.shared.saveSeen()
            })
        }
        baselined = true
        UserDefaults.standard.set(true, forKey: "baselined")
        saveSeen()
    }

    private func saveSeen() { UserDefaults.standard.set(Array(seen), forKey: "seen") }

    // Tickets the /oncall-critical skill already handled (it writes this file); no need to ping about those.
    private static func processedBySkill() -> Set<String> {
        let path = NSHomeDirectory() + "/drivetrain/oncall-critical/processed.tsv"
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        return Set(text.split(separator: "\n").compactMap { $0.split(separator: "\t").first.map(String.init) })
    }

    // MARK: actions

    // Go to the running session's tab, else resume one we started, else start one.
    // Running in a tab we didn't open → error: we can't find that tab.
    func startOrResume(_ id: String) {
        guard id.range(of: #"^[A-Z]+-[0-9]+$"#, options: .regularExpression) != nil else { return }
        running = Sessions.running(tickets.map(\.id))
        if running.contains(id) {
            guard let tid = started[id], !tid.isEmpty else {
                actionError = "\(id) has a Claude session running in a terminal this app didn't open."
                return
            }
            do { try Ghostty.focus(tid); actionError = nil }
            catch { actionError = Self.ghosttyMessage(error, doing: "find the session's tab") }
            return
        }
        let cmd = started[id] != nil ? "claude --resume \(id)" : "claude -n \(id) '/oncall-critical \(id)'"
        do {
            started[id] = try Ghostty.open(cmd)
            UserDefaults.standard.set(started, forKey: "started")
            actionError = nil
        } catch {
            actionError = Self.ghosttyMessage(error, doing: "open a tab")
        }
    }

    private static func ghosttyMessage(_ e: Error, doing: String) -> String {
        if (e as? Err)?.code == Ghostty.notAllowed {
            return "Allow On-call Critical to control Ghostty: System Settings → Privacy & Security → Automation."
        }
        NSLog("oncall-critical: Ghostty \(doing) failed: \(e)")
        return "Ghostty couldn't \(doing): \(e.localizedDescription)"
    }

    func open(_ t: Ticket) { if let u = URL(string: t.url) { NSWorkspace.shared.open(u) } }

    func login() async {
        do { setCreds(try await LinearAuth.login(clientID: clientID.trimmingCharacters(in: .whitespaces))); fetchError = nil; await refresh() }
        catch { actionError = error.localizedDescription }
    }

    func useKey(_ key: String) async {
        setCreds(Creds(kind: "apikey", token: key.trimmingCharacters(in: .whitespaces)))
        fetchError = nil
        await refresh()
    }

    func logout() { setCreds(nil); tickets = []; viewer = ""; fetchError = nil }

    private func setCreds(_ c: Creds?) {
        creds = c
        if let e = Keychain.save(c) { NSLog("oncall-critical: \(e)"); actionError = e }
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                newValue ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister()
                if SMAppService.mainApp.status == .requiresApproval {
                    actionError = "Approve On-call Critical in System Settings → General → Login Items."
                    SMAppService.openSystemSettingsLoginItems()
                }
            } catch {
                actionError = "Launch at login: \(error.localizedDescription)"
            }
            objectWillChange.send()
        }
    }
}
