import AppKit
import Combine
import UserNotifications

// Native NSMenu in the menu bar (rounded, translucent, hover highlight, submenus) — the
// SwiftUI MenuBarExtra window looked like a plain panel.
@main @MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    static func main() {
        let app = NSApplication.shared
        let d = AppDelegate()
        app.delegate = d
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var sub: AnyCancellable?
    private var store: Store { Store.shared }
    // Rebuilding an open menu closes the submenu under the cursor; wait until it closes.
    private var menuOpen = false, menuDirty = false

    func applicationDidFinishLaunching(_ n: Notification) {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        c.setNotificationCategories([UNNotificationCategory(
            identifier: "TICKET",
            actions: [UNNotificationAction(identifier: "START", title: "Start Claude session", options: [.foreground]),
                      UNNotificationAction(identifier: "REMIND", title: "Remind me in 1 hour", options: []),
                      UNNotificationAction(identifier: "OPEN", title: "Open in Linear", options: [.foreground])],
            intentIdentifiers: [])])
        c.requestAuthorization(options: [.alert, .sound]) { ok, err in
            NSLog("oncall-critical: notification authorization ok=\(ok) error=\(String(describing: err))")
            Task { @MainActor in Store.shared.checkNotifications() }   // the "Notifications are off" item covers a refusal
        }

        menu.delegate = self
        status.menu = menu
        // Store publishes before the change lands; rebuild on the next turn.
        sub = store.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.changed() } }
        render()
        store.begin()
    }

    func menuWillOpen(_ m: NSMenu) {
        guard m === menu else { return }
        menuOpen = true
        store.checkNotifications()   // permission may have changed in System Settings
        Task { await store.refresh() }
    }

    func menuDidClose(_ m: NSMenu) {
        guard m === menu else { return }
        menuOpen = false
        if menuDirty { renderMenu() }
    }

    private func changed() {
        renderButton()
        if menuOpen { menuDirty = true } else { renderMenu() }
    }

    // MARK: menu bar button

    private func render() {
        renderButton()
        renderMenu()
    }

    private func renderButton() {
        guard let b = status.button else { return }
        let new = store.group(.new).count
        let (symbol, count): (String, Int?) =
            store.offline ? ("wifi.slash", nil)
            : store.creds == nil || (store.fetchError != nil && store.tickets.isEmpty) ? ("exclamationmark.shield", nil)
            : new > 0 ? ("exclamationmark.triangle.fill", new)
            : ("checkmark.shield", store.group(.progress).count)
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "On-call Critical")
        b.image?.isTemplate = true
        b.imagePosition = .imageLeading
        b.title = count.map { " \($0)" } ?? ""
        b.toolTip = summary
    }

    private var summary: String {
        "\(store.group(.new).count) new · \(store.group(.progress).count) in progress · \(store.group(.waiting).count) waiting · \(store.group(.done).count) done · last 7 days"
    }

    // MARK: menu

    private func renderMenu() {
        menuDirty = false
        menu.removeAllItems()
        if store.creds == nil {
            menu.addItem(info("Not logged in to Linear"))
            menu.addItem(.separator())
            menu.addItem(Item("Log in with API key…") { [weak self] in self?.askAPIKey() })
            menu.addItem(Item("Log in with Linear (OAuth)…") { [weak self] in self?.askOAuth() })
        } else {
            if store.updated == nil, store.fetchError == nil {
                menu.addItem(info("Loading Critical tickets…"))
            } else if store.tickets.isEmpty {
                let clear = info("All clear · no Critical tickets for you")
                clear.image = NSImage(systemSymbolName: "checkmark.seal.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [.systemGreen]))
                menu.addItem(clear)
            } else {
                menu.addItem(info(summary, size: 11))
            }
            for (g, title) in [(Ticket.Group.new, "New"), (.progress, "In progress"), (.waiting, "Waiting on verification")]
            where !store.group(g).isEmpty {
                menu.addItem(.separator())
                menu.addItem(.sectionHeader(title: title))
                store.group(g).forEach { menu.addItem(row($0)) }
            }
            let done = store.group(.done)
            if !done.isEmpty {
                menu.addItem(.separator())
                let d = NSMenuItem(title: "Done · last 7 days (\(done.count))", action: nil, keyEquivalent: "")
                d.image = Self.dot(.systemGreen)
                d.submenu = NSMenu()
                done.forEach { d.submenu?.addItem(row($0)) }
                menu.addItem(d)
            }
        }
        if store.offline {
            menu.addItem(.separator())
            menu.addItem(info("Offline · showing the last list"))
        }
        if store.notificationsOff {
            menu.addItem(.separator())
            menu.addItem(Item("Notifications are off · turn on…", symbol: "bell.slash") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
            })
        }
        if store.fetchError != nil || store.actionError != nil { menu.addItem(.separator()) }
        if let e = store.fetchError { menu.addItem(Self.red(info(e), e)) }
        if let e = store.actionError {   // click to dismiss
            menu.addItem(Self.red(Item(e) { Store.shared.actionError = nil }, e))
        }
        menu.addItem(.separator())
        if store.creds != nil {
            let who = store.viewer.isEmpty ? "Linear" : store.viewer
            let when = store.updated.map { " · updated \(RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date()))" } ?? ""
            menu.addItem(info(who + when, size: 11))
        }
        menu.addItem(Item("Refresh", key: "r", symbol: "arrow.clockwise") { [weak self] in Task { await self?.store.refresh() } })
        let test = Item("Send test notification", key: "r", symbol: "bell") { [weak self] in self?.store.testNotification() }
        test.keyEquivalentModifierMask = [.command, .option]
        test.isAlternate = true   // shows in place of Refresh while ⌥ is held
        menu.addItem(test)
        let settings = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settings.submenu = NSMenu()
        let login = Item("Launch at login") { [weak self] in self?.store.launchAtLogin.toggle() }
        login.state = store.launchAtLogin ? .on : .off
        settings.submenu?.addItem(login)
        if store.creds != nil {
            settings.submenu?.addItem(.separator())
            settings.submenu?.addItem(Item("Log out of Linear", symbol: "rectangle.portrait.and.arrow.right") { [weak self] in self?.store.logout() })
        }
        menu.addItem(settings)
        menu.addItem(Item("About On-call Critical", symbol: "info.circle") {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.orderFrontStandardAboutPanel(options: [
                .credits: NSAttributedString(string: "Your Critical Linear tickets, one click from a Claude session.",
                                             attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])])
        })
        menu.addItem(.separator())
        menu.addItem(Item("Quit On-call Critical", key: "q") { NSApp.terminate(nil) })
    }

    private func row(_ t: Ticket) -> NSMenuItem {
        let i = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let s = NSMutableAttributedString(string: (t.tenant ?? t.id) + "  ",
                                          attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)])
        s.append(NSAttributedString(string: t.short.clip(52), attributes: [.font: NSFont.menuFont(ofSize: 0)]))
        i.attributedTitle = s
        i.image = Self.dot(Self.color(t.group))
        i.toolTip = "\(t.title)\n\(t.details)"
        let running = store.running.contains(t.id)
        let remindAt = store.reminders[t.id].map { Self.time($0) }
        let badge = [running ? "running" : nil, remindAt.map { "⏰ \($0)" }].compactMap { $0 }.joined(separator: " · ")
        if !badge.isEmpty { i.badge = NSMenuItemBadge(string: badge) }

        let m = NSMenu()
        m.addItem(info(t.title.clip(90), size: 12))
        m.addItem(info(t.details, size: 11))
        m.addItem(.separator())
        if t.group != .done {
            let (title, symbol) = running ? ("Go to Claude session", "terminal")
                : store.started[t.id] != nil ? ("Resume Claude session", "arrow.uturn.forward") : ("Start Claude session", "play.fill")
            m.addItem(Item(title, symbol: symbol) { [weak self] in self?.store.startOrResume(t.id) })
        }
        m.addItem(Item("Open in Linear", symbol: "arrow.up.right.square") { [weak self] in self?.store.open(t) })
        if t.group != .done {
            m.addItem(.separator())
            if let at = remindAt {
                m.addItem(info("Reminder at \(at)", size: 12))
                m.addItem(Item("Cancel reminder", symbol: "bell.slash") { [weak self] in self?.store.cancelReminder(t.id) })
            }
            let r = NSMenuItem(title: remindAt == nil ? "Remind me" : "Change reminder", action: nil, keyEquivalent: "")
            r.image = NSImage(systemSymbolName: "alarm", accessibilityDescription: nil)
            r.submenu = NSMenu()
            // Hold ⌥ for the short alternates. nil secs = tomorrow 9:00, worked out at click time.
            for (label, secs, alt, altSecs): (String, TimeInterval?, String?, TimeInterval) in [("In 30 minutes", 1800, "In 5 minutes", 300),
                                                ("In 1 hour", 3600, "In 10 minutes", 600),
                                                ("In 3 hours", 10800, "In 15 minutes", 900),
                                                ("Tomorrow 9:00", nil, nil, 0)] {
                r.submenu?.addItem(Item(label) { [weak self] in
                    self?.store.remind(id: t.id, title: t.title, url: t.url, in: secs ?? Store.untilTomorrowMorning())
                })
                guard let alt else { continue }
                let short = Item(alt) { [weak self] in self?.store.remind(id: t.id, title: t.title, url: t.url, in: altSecs) }
                short.keyEquivalentModifierMask = .option
                short.isAlternate = true
                r.submenu?.addItem(short)
            }
            m.addItem(r)
        }
        i.submenu = m
        return i
    }

    private static func time(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "h:mm a" : "EEE h:mm a"
        return f.string(from: d)
    }

    private static func red(_ i: NSMenuItem, _ s: String) -> NSMenuItem {
        i.attributedTitle = NSAttributedString(string: s, attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.menuFont(ofSize: 12)])
        return i
    }

    private func info(_ s: String, size: CGFloat = 13) -> NSMenuItem {
        let i = NSMenuItem(title: s, action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: s, attributes: [.font: NSFont.menuFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor])
        i.isEnabled = false
        return i
    }

    private static func color(_ g: Ticket.Group) -> NSColor {
        switch g { case .new: .systemRed; case .progress: .systemOrange; case .waiting: .systemGray; case .done: .systemGreen }
    }

    // Non-template image, so the menu keeps its color.
    private static func dot(_ c: NSColor) -> NSImage {
        let img = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { r in
            c.setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill(); return true
        }
        img.isTemplate = false
        return img
    }

    // MARK: login dialogs (menus can't hold text fields)

    private func ask(_ title: String, _ text: String, secure: Bool, value: String = "") -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        let f: NSTextField = secure ? NSSecureTextField() : NSTextField()
        f.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        f.stringValue = value
        a.accessoryView = f
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let v = f.stringValue.trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }

    private func askAPIKey() {
        guard let k = ask("Linear API key", "Linear → Settings → Security & access → API keys. Stored in your Keychain.", secure: true) else { return }
        Task { await store.useKey(k) }
    }

    private func askOAuth() {
        guard let id = ask("Linear OAuth client ID",
                           "A Linear admin registers the app once (Settings → API → OAuth applications) with callback URL \(LinearAuth.redirect).",
                           secure: false, value: store.clientID) else { return }
        store.clientID = id
        Task { await store.login() }
    }

    // MARK: notifications

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        let info = r.notification.request.content.userInfo
        guard let id = info["id"] as? String else { return }
        let urlString = info["url"] as? String ?? ""
        let title = info["title"] as? String ?? id
        let action = r.actionIdentifier
        await MainActor.run {
            switch action {
            case "START": Store.shared.startOrResume(id)
            case "REMIND": Store.shared.remind(id: id, title: title, url: urlString, in: 3600)
            case UNNotificationDismissActionIdentifier: break
            default: if let u = URL(string: urlString) { NSWorkspace.shared.open(u) }
            }
        }
    }
}

// Menu item with a closure action.
final class Item: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, key: String = "", symbol: String? = nil, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

extension String {
    func clip(_ n: Int) -> String { count > n ? String(prefix(n - 1)) + "…" : self }
}
