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
    var hidden: Bool {   // states Linear doesn't count as closed but on-call doesn't care about
        state.type == "canceled" || state.name.range(of: "Duplicate|Parked|Backlog|Future", options: .regularExpression) != nil
    }
    var bot: Bool { labels.nodes.contains { $0.name == "tess-oncall-bot" } }

    // "T680 – Board ARR …" → tenant "T680", short "Board ARR …"
    private static let prefix = try! NSRegularExpression(pattern: #"^\s*T?\s*:?\s*([0-9]{3,4})\b\s*[-–:]?\s*"#)
    private var prefixMatch: NSTextCheckingResult? {
        Self.prefix.firstMatch(in: title, range: NSRange(title.startIndex..., in: title))
    }
    var tenant: String? { prefixMatch.flatMap { Range($0.range(at: 1), in: title) }.map { "T" + title[$0] } }
    var short: String { prefixMatch.flatMap { Range($0.range, in: title) }.map { String(title[$0.upperBound...]) } ?? title }

    private static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    var created: Date { Self.iso.date(from: createdAt) ?? .distantPast }
    var completed: Date? { completedAt.flatMap { Self.iso.date(from: $0) } }
    var age: String { let d = Int(Date().timeIntervalSince(created) / 86400); return d < 1 ? "today" : "\(d)d" }
}

@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    @Published var tickets: [Ticket] = []
    @Published var viewer = ""
    @Published var error: String?
    @Published var updated: Date?
    @Published var running: Set<String> = []
    @Published var offline = false
    @Published var reminders: [String: Date] = [:]   // ticket → when its reminder fires
    @Published var notificationsOff = false
    private let net = NWPathMonitor()
    @Published var creds = Keychain.load()
    @Published var clientID = UserDefaults.standard.string(forKey: "clientID") ?? "" {
        didSet { UserDefaults.standard.set(clientID, forKey: "clientID") }
    }

    // Tickets already notified (first poll only records, so existing tickets don't all fire).
    private var seen = Set(UserDefaults.standard.stringArray(forKey: "seen") ?? [])
    private var baselined = UserDefaults.standard.bool(forKey: "baselined")
    // Ticket → Ghostty terminal id of the session we started ("" if unknown).
    @Published var started = UserDefaults.standard.dictionary(forKey: "started") as? [String: String] ?? [:]
    private var timer: Timer?
    private var refreshing = false

    func begin() {
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in Task { @MainActor in await Store.shared.refresh() } }
        // Network back → refresh; offline → gray icon instead of an error.
        net.pathUpdateHandler = { path in
            Task { @MainActor in
                let s = Store.shared, off = path.status != .satisfied
                let back = s.offline && !off
                s.offline = off
                if off { s.error = nil }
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

    // Reminders are ordinary scheduled notifications ("remind-ENG-X"); macOS keeps them across restarts.
    func remind(id: String, title: String, url: String, in seconds: TimeInterval) {
        let c = UNMutableNotificationContent()
        c.title = "Reminder: \(id)"
        c.body = title
        c.sound = .default
        c.categoryIdentifier = "TICKET"
        c.userInfo = ["id": id, "url": url, "title": title]
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        Self.post(UNNotificationRequest(identifier: "remind-\(id)", content: c, trigger: trigger))
        reminders[id] = Date().addingTimeInterval(seconds)
    }

    func cancelReminder(_ id: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["remind-\(id)"])
        reminders[id] = nil
    }

    func loadReminders() {
        UNUserNotificationCenter.current().getPendingNotificationRequests { reqs in
            let r = Dictionary(reqs.compactMap { q -> (String, Date)? in
                guard q.identifier.hasPrefix("remind-"),
                      let d = (q.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate() else { return nil }
                return (String(q.identifier.dropFirst(7)), d)
            }, uniquingKeysWith: { a, _ in a })
            Task { @MainActor in Store.shared.reminders = r }
        }
    }

    /// Seconds until the next 9:00 local time.
    static var untilTomorrowMorning: TimeInterval {
        let cal = Calendar.current
        let next = cal.nextDate(after: Date(), matching: DateComponents(hour: 9, minute: 0), matchingPolicy: .nextTime) ?? Date().addingTimeInterval(86400)
        return next.timeIntervalSinceNow
    }

    static func post(_ r: UNNotificationRequest) {
        UNUserNotificationCenter.current().add(r) { err in
            NSLog("oncall-critical: add \(r.identifier) error=\(String(describing: err))")
            if let err { Task { @MainActor in Store.shared.error = "Notification failed: \(err.localizedDescription)" } }
        }
    }

    func checkNotifications() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            NSLog("oncall-critical: notification status=\(s.authorizationStatus.rawValue) alert=\(s.alertSetting.rawValue)")
            let off = s.authorizationStatus == .denied
            Task { @MainActor in
                let s = Store.shared
                if s.notificationsOff != off { s.notificationsOff = off }
                if !off, s.error?.hasPrefix("Notification") == true { s.error = nil }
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

    func group(_ g: Ticket.Group) -> [Ticket] { tickets.filter { $0.group == g } }

    func refresh() async {
        guard var cr = creds, !refreshing else { return }   // menu open + timer can overlap
        refreshing = true
        defer { refreshing = false }
        do {
            if cr.kind == "oauth", let exp = cr.expiry, exp < Date().addingTimeInterval(120) {
                cr = try await LinearAuth.refresh(cr, clientID: clientID); setCreds(cr)
            }
            let (v, all) = try await LinearAPI.fetch(cr)
            viewer = v
            tickets = all.filter { t in
                guard !t.hidden else { return false }
                if let c = t.completed { return Date().timeIntervalSince(c) <= 7 * 86400 }
                return Date().timeIntervalSince(t.created) <= Double(LinearAPI.days) * 86400
            }.sorted { ($0.group.rawValue, $1.created) < ($1.group.rawValue, $0.created) }
            running = Sessions.running(tickets.map(\.id))
            loadReminders()   // drops ones that already fired
            error = nil
            updated = Date()
            notifyNew()
        } catch is Unauthorized {
            if cr.kind == "oauth", cr.refresh != nil, let fresh = try? await LinearAuth.refresh(cr, clientID: clientID) {
                setCreds(fresh); refreshing = false; await refresh()
            } else {
                setCreds(nil); error = "Linear login expired. Log in again."
            }
        } catch {
            if !offline { self.error = error.localizedDescription }
        }
    }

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
            Self.post(UNNotificationRequest(identifier: t.id, content: c, trigger: nil))
        }
        baselined = true
        UserDefaults.standard.set(Array(seen), forKey: "seen")
        UserDefaults.standard.set(true, forKey: "baselined")
    }

    // Tickets the /oncall-critical skill already handled; no need to ping about those.
    private static func processedBySkill() -> Set<String> {
        let path = NSHomeDirectory() + "/drivetrain/oncall-critical/processed.tsv"
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        return Set(text.split(separator: "\n").compactMap { $0.split(separator: "\t").first.map(String.init) })
    }

    // ▶️: focus the running session's tab, else resume a session we started, else start one.
    func startOrResume(_ id: String) {
        guard id.range(of: #"^[A-Z]+-[0-9]+$"#, options: .regularExpression) != nil else { return }
        running = Sessions.running(tickets.map(\.id))
        if running.contains(id) {
            if let tid = started[id], !tid.isEmpty, Ghostty.focus(tid) { return }
            error = "\(id) already has a Claude session running in another terminal."
            return
        }
        let cmd = started[id] != nil ? "claude --resume \(id)" : "claude -n \(id) '/oncall-critical \(id)'"
        do {
            started[id] = try Ghostty.open(cmd)
            UserDefaults.standard.set(started, forKey: "started")
            error = nil
        } catch {
            self.error = "Ghostty: \(error.localizedDescription)"
        }
    }

    func open(_ t: Ticket) { if let u = URL(string: t.url) { NSWorkspace.shared.open(u) } }

    func login() async {
        do { setCreds(try await LinearAuth.login(clientID: clientID.trimmingCharacters(in: .whitespaces))); error = nil; await refresh() }
        catch { self.error = error.localizedDescription }
    }

    func useKey(_ key: String) async {
        setCreds(Creds(kind: "apikey", token: key.trimmingCharacters(in: .whitespaces)))
        await refresh()
    }

    func logout() { setCreds(nil); tickets = []; viewer = "" }

    private func setCreds(_ c: Creds?) { creds = c; Keychain.save(c) }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { newValue ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
            catch { self.error = "Launch at login: \(error.localizedDescription)" }
            objectWillChange.send()
        }
    }
}
