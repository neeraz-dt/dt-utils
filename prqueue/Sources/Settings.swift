import SwiftUI
import UserNotifications
import ServiceManagement

// Settings window, laid out like System Settings. Opens on first run (no repos yet) and from the menu.
// Every control writes straight to the Queue: no Save button.
@MainActor final class SettingsModel: ObservableObject {
    enum GH: Equatable { case checking, missing, loggedOut(String), ok(String) }

    // github is the account card at the top of the sidebar; the rest are sidebar rows.
    enum Pane: String, CaseIterable, Identifiable {
        case github, general, merging, repos, notifications, about
        var id: Self { self }
        var title: String {
            switch self {
            case .github: "Account"; case .general: "General"; case .merging: "Merging"
            case .repos: "Repos"; case .notifications: "Notifications"; case .about: "About"
            }
        }
        var symbol: String {
            switch self {
            case .github: "person.fill"; case .general: "gearshape.fill"; case .merging: "arrow.triangle.merge"
            case .repos: "folder.fill"; case .notifications: "bell.badge.fill"; case .about: "info.circle.fill"
            }
        }
        var color: Color {
            switch self {
            case .github: .indigo; case .general: .gray; case .merging: .purple
            case .repos: .blue; case .notifications: .red; case .about: .teal
            }
        }
    }

    @Published var pane: Pane?
    @Published var gh = GH.checking
    @Published var notifications = UNAuthorizationStatus.notDetermined
    @Published var shown: [String]          // your repos, then suggestions; never reordered by a toggle
    @Published var typed = ""
    let q: Queue
    let checkUpdates: () -> Void
    private let bundled = Bundle.main.bundleIdentifier != nil   // run bare (swift run): no notifications, no login item

    init(_ q: Queue, checkUpdates: @escaping () -> Void) {
        self.q = q; self.checkUpdates = checkUpdates
        shown = q.repos
        // `--settings merging` opens that pane.
        let args = CommandLine.arguments
        let asked = args.firstIndex(of: "--settings").flatMap { args.indices.contains($0 + 1) ? Pane(rawValue: args[$0 + 1]) : nil }
        pane = asked ?? (q.repos.isEmpty ? .github : .general)
    }

    // A Queue setting as a SwiftUI binding.
    func bind<T>(_ path: ReferenceWritableKeyPath<Queue, T>) -> Binding<T> {
        Binding(get: { self.q[keyPath: path] }, set: { self.objectWillChange.send(); self.q[keyPath: path] = $0 })
    }

    func repoOn(_ r: String) -> Binding<Bool> {
        Binding(get: { self.q.hasRepo(r) }, set: { on in
            self.objectWillChange.send()
            if on { if !self.q.hasRepo(r) { self.q.repos.append(r) } }
            else { self.q.repos.removeAll { $0.lowercased() == r.lowercased() } }
        })
    }

    // Branches with PRs queued now, plus any already set to keep order.
    var branches: [String] { Set(q.entries.map(\.branchKey)).union(q.keepOrder).sorted() }

    func noteOn(_ kind: NoteKind) -> Binding<Bool> {
        Binding(get: { !self.q.mutedNotes.contains(kind.rawValue) }, set: { on in
            self.objectWillChange.send()
            if on { self.q.mutedNotes.remove(kind.rawValue) } else { self.q.mutedNotes.insert(kind.rawValue) }
        })
    }

    func keepOrderOn(_ key: String) -> Binding<Bool> {
        Binding(get: { self.q.keepOrder.contains(key) }, set: { on in
            self.objectWillChange.send()
            if on { self.q.keepOrder.insert(key) } else { self.q.keepOrder.remove(key) }
        })
    }

    var startAtLogin: Binding<Bool> {
        Binding(get: { SMAppService.mainApp.status == .enabled }, set: { on in
            guard self.bundled else { return }
            self.objectWillChange.send()
            do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
            catch { postNotification("Couldn't change Start at login: \(error.localizedDescription)") }
        })
    }

    // Red dot in the sidebar.
    func needsLook(_ p: Pane) -> Bool {
        switch p {
        case .github: if case .ok = gh { false } else if case .checking = gh { false } else { true }
        case .repos: q.repos.isEmpty
        case .notifications: notifications == .denied
        default: false
        }
    }

    // gh first: everything else needs it. Then suggest repos you've opened PRs in lately.
    func check() async {
        gh = .checking
        if bundled { notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
        do {
            let d = try await q.gh(["api", "user", "-q", ".login"])
            gh = .ok(String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            gh = (error as NSError).code == 127 ? .missing : .loggedOut(error.localizedDescription)
            return
        }
        if q.repos.isEmpty { pane = .repos }   // first run: gh is fine, so the next step is picking repos
        guard let d = try? await q.gh(["search", "prs", "--author", "@me", "--sort", "updated", "--limit", "100",
                                       "--json", "repository", "-q", ".[].repository.nameWithOwner"]) else { return }
        for r in String(decoding: d, as: UTF8.self).split(separator: "\n").map(String.init)
        where !shown.contains(where: { $0.lowercased() == r.lowercased() }) { shown.append(r) }
    }

    func allowNotifications() async {
        guard bundled else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func addTyped() {
        guard let r = parseRepo(typed) else { return }
        if !shown.contains(where: { $0.lowercased() == r.lowercased() }) { shown.append(r) }
        repoOn(r).wrappedValue = true
        typed = ""
    }
}

// MARK: - Look

enum Brand {   // the app icon's gradient
    static let a = Color(red: 0.30, green: 0.36, blue: 0.95)
    static let b = Color(red: 0.52, green: 0.25, blue: 0.85)
    static let gradient = LinearGradient(colors: [a, b], startPoint: .topLeading, endPoint: .bottomTrailing)
}

// See-through blur of what's behind the window, as in Raycast. Always on: following the window's focus
// turns it flat gray whenever the window isn't in front.
struct Blur: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView(); v.material = material; v.blendingMode = .behindWindow; v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

// Small rounded colored square with a white symbol.
struct Chip: View {
    let symbol: String, color: Color
    var size: CGFloat = 20
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(color.gradient)
            .overlay(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).strokeBorder(.white.opacity(0.15), lineWidth: 0.5))
            .overlay(Image(systemName: symbol).font(.system(size: size * 0.52, weight: .semibold)).foregroundStyle(.white))
            .frame(width: size, height: size)
    }
}

// GitHub picture of a user or org; their initial until it loads, or offline.
struct Avatar: View {
    let owner: String
    var size: CGFloat = 22
    var body: some View {
        AsyncImage(url: URL(string: "https://github.com/\(owner).png?size=\(Int(size * 2))")) { img in
            img.resizable().scaledToFill()
        } placeholder: {
            Circle().fill(Brand.gradient)
                .overlay(Text(owner.prefix(1).uppercased()).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white))
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
    }
}

// A section: optional title above, rounded card, optional note below.
struct SettingsGroup<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { Text(title).font(.system(size: 13, weight: .semibold)).padding(.leading, 2) }
            VStack(spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
            if let footer {
                Text(footer).font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.horizontal, 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// Label (and optional note) on the left, control on the right.
struct SettingRow<Trailing: View>: View {
    let title: String
    var detail: String? = nil
    var icon: (String, Color)? = nil
    var divider = true
    @ViewBuilder var trailing: Trailing
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let icon { Chip(symbol: icon.0, color: icon.1, size: 22) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13))
                    if let detail {
                        Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 16)
                trailing
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .frame(minHeight: 44)
            if divider { Divider().padding(.leading, icon == nil ? 14 : 46) }
        }
    }
}

struct Pill: View {
    let text: String, color: Color
    var body: some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.15)))
    }
}

// MARK: - Window

struct SettingsView: View {
    @ObservedObject var m: SettingsModel
    typealias Pane = SettingsModel.Pane

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 230)
                .background(Theme.panel(m.q))   // same as the panel, so the sliders in General show their effect here
                .background(Blur(material: .sidebar))
                // Drawn over the sidebar's edge, not as its own column: a gap between the two blurs shows raw background.
                .overlay(alignment: .trailing) { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1) }
            ScrollView {
                VStack(alignment: .leading, spacing: 24) { page(m.pane ?? .general) }
                    .padding(.horizontal, 28).padding(.top, 48).padding(.bottom, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.panel(m.q))
            .background(Blur(material: .underWindowBackground))
        }
        .background(Blur(material: .underWindowBackground))   // backstop: nothing see-through without blur
        .ignoresSafeArea()
        .frame(minWidth: 680, idealWidth: 780, maxWidth: .infinity, minHeight: 440, idealHeight: 560, maxHeight: .infinity)
        .task { await m.check() }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            account.padding(.bottom, 10)
            ForEach([Pane.general, .merging, .repos, .notifications], id: \.self) { item($0) }
            Spacer().frame(height: 14)
            item(.about)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 46)   // below the traffic lights
    }

    private var account: some View {
        let login: String? = if case .ok(let l) = m.gh { l } else { nil }
        return Button { m.pane = .github } label: {
            HStack(spacing: 10) {
                if let login { Avatar(owner: login, size: 32) } else { Chip(symbol: "person.fill", color: .gray, size: 32) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(login ?? "Not connected").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(login == nil ? "Set up GitHub" : "GitHub account").font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if m.needsLook(.github) { Circle().fill(.red).frame(width: 7, height: 7) }
            }
            .padding(8)
            .background(selection(m.pane == .github))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func item(_ p: Pane) -> some View {
        Button { m.pane = p } label: {
            HStack(spacing: 9) {
                Chip(symbol: p.symbol, color: p.color)
                Text(p.title).font(.system(size: 13))
                Spacer(minLength: 4)
                if m.needsLook(p) { Circle().fill(.red).frame(width: 6, height: 6) }
                if let b = badge(p) { Text(b).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).monospacedDigit() }
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(selection(m.pane == p))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func badge(_ p: Pane) -> String? {
        switch p {
        case .repos: m.q.repos.isEmpty ? nil : "\(m.q.repos.count)"
        case .notifications: m.notifications == .denied ? "Off" : nil
        default: nil
        }
    }

    // Soft gray, like Finder and Raycast, not the accent blue.
    @ViewBuilder private func selection(_ on: Bool) -> some View {
        if on { RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.1)) }
    }

    // MARK: Pages

    @ViewBuilder private func page(_ p: Pane) -> some View {
        switch p {
        case .github: githubPage
        case .general:
            SettingsGroup {
                SettingRow(title: "Running", detail: "On: updates and merges queued PRs as you, without asking. Off: only shows their status.") {
                    toggle(m.bind(\.running))
                }
                SettingRow(title: "Auto-add my approved PRs",
                           detail: "Adds your open, approved, non-draft PRs. One you remove by hand isn't added again.") {
                    toggle(m.bind(\.autoAdd))
                }
                SettingRow(title: "Start at login", divider: false) { toggle(m.startAtLogin) }
            }
            SettingsGroup(title: "Look", footer: "Applies to the panel and this window. Defaults: 75% dark, 0% light.") {
                SettingRow(title: "Theme", detail: "System follows macOS.") {
                    Picker("Theme", selection: m.bind(\.theme)) {
                        ForEach(ThemeChoice.allCases, id: \.self) { Text($0.rawValue.capitalized) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                SettingRow(title: "Dark theme", detail: "Higher is darker.") { strength("Dark theme", m.bind(\.darkness)) }
                SettingRow(title: "Light theme", detail: "Higher is lighter.", divider: false) { strength("Light theme", m.bind(\.lightness)) }
            }
        case .merging: mergingPage
        case .repos: reposPage
        case .notifications: notificationsPage
        case .about: aboutPage
        }
    }

    private func toggle(_ b: Binding<Bool>) -> some View {
        Toggle("", isOn: b).labelsHidden().toggleStyle(.switch).controlSize(.small)
    }

    private func strength(_ name: String, _ b: Binding<Double>) -> some View {
        HStack(spacing: 8) {
            Slider(value: b, in: 0...0.9) { Text(name) }.labelsHidden().controlSize(.small).frame(width: 160)
            Text(b.wrappedValue, format: .percent.precision(.fractionLength(0)))
                .font(.system(size: 11.5)).foregroundStyle(.secondary).monospacedDigit().frame(width: 34, alignment: .trailing)
        }
    }

    private var mergingPage: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsGroup(title: "Default merge method",
                          footer: "If a repo doesn't allow this one, its PRs use one it does. To change one PR: right-click its row in the panel, then Merge With.") {
                HStack(spacing: 14) { ForEach(MergeMethod.allCases, id: \.self) { methodTile($0) } }.padding(14)
            }
            SettingsGroup(title: "Keep order",
                          footer: "On: PRs into that branch merge strictly in list order. Off: whichever approved PR is ready first.") {
                if m.branches.isEmpty {
                    SettingRow(title: "No branches yet", detail: "A branch shows up here once a PR into it is queued.",
                               divider: false) { EmptyView() }
                }
                ForEach(m.branches, id: \.self) { key in
                    let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                    SettingRow(title: "\(repoName(parts[0]))  ›  \(parts.count > 1 ? parts[1] : "")",
                               icon: ("arrow.triangle.branch", .purple), divider: key != m.branches.last) {
                        toggle(m.keepOrderOn(key))
                    }
                }
            }
        }
    }

    // A picture tile per method, like Raycast's Window Mode.
    private func methodTile(_ how: MergeMethod) -> some View {
        let on = m.q.mergeMethod == how
        return Button { m.bind(\.mergeMethod).wrappedValue = how } label: {
            VStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(on ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Color.primary.opacity(0.06)))
                    illustration(how).foregroundStyle(on ? Color.white : Color.secondary)
                }
                .frame(height: 88)
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(on ? Color.white.opacity(0.25) : Color.primary.opacity(0.08), lineWidth: on ? 1 : 0.5))
                .shadow(color: on ? Brand.b.opacity(0.35) : .clear, radius: 10, y: 4)
                Text(how.label).font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background { if on { Capsule().fill(Color.primary.opacity(0.12)) } }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .animation(.snappy(duration: 0.2), value: on)
    }

    // Squash: several commits become one. Merge commit: two lines joined. Rebase: the commits, one after another.
    @ViewBuilder private func illustration(_ how: MergeMethod) -> some View {
        switch how {
        case .squash:
            HStack(spacing: 7) {
                ForEach(0..<3, id: \.self) { _ in Circle().frame(width: 9, height: 9) }
                Image(systemName: "arrow.right").font(.system(size: 12, weight: .bold)).padding(.horizontal, 4)
                Circle().frame(width: 15, height: 15)
            }
        case .merge:
            Image(systemName: "arrow.triangle.merge").font(.system(size: 30, weight: .medium))
        case .rebase:
            HStack(spacing: 0) {
                ForEach(0..<4, id: \.self) { n in
                    if n > 0 { Rectangle().frame(width: 12, height: 2) }
                    Circle().frame(width: 10, height: 10)
                }
            }
        }
    }

    private var reposPage: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsGroup(title: "Repos",
                          footer: "Your PRs (in the panel) lists your open PRs in the repos switched on. Pasting a PR link from another repo adds it.") {
                if m.shown.isEmpty {
                    SettingRow(title: "No suggestions yet", detail: "Add a repo below.", divider: false) { EmptyView() }
                }
                ForEach(m.shown, id: \.self) { r in
                    let owner = String(r.split(separator: "/").first ?? "")
                    VStack(spacing: 0) {
                        HStack(spacing: 10) {
                            Avatar(owner: owner, size: 24)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(repoName(r)).font(.system(size: 13, weight: .medium))
                                Text(owner).font(.system(size: 11.5)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            toggle(m.repoOn(r))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        if r != m.shown.last { Divider().padding(.leading, 48) }
                    }
                }
            }
            SettingsGroup(title: "Add a repo") {
                HStack(spacing: 10) {
                    Image(systemName: "plus.circle.fill").foregroundStyle(.secondary)
                    TextField("owner/repo or a GitHub link", text: $m.typed).textFieldStyle(.plain).onSubmit(m.addTyped)
                    Button("Add", action: m.addTyped).controlSize(.small).disabled(parseRepo(m.typed) == nil)
                }
                .padding(.horizontal, 14).frame(height: 44)
            }
        }
    }

    @ViewBuilder private var githubPage: some View {
        switch m.gh {
        case .checking:
            SettingsGroup {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Checking gh…").foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
        case .ok(let login):
            SettingsGroup(footer: "Every update and merge is done as this account, through the gh CLI.") {
                HStack(spacing: 14) {
                    Avatar(owner: login, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(login).font(.system(size: 15, weight: .semibold))
                        Text("Logged in with gh").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Pill(text: "Connected", color: .green)
                }
                .padding(14)
                Divider()
                SettingRow(title: "Check the login again", divider: false) {
                    Button("Check") { Task { await m.check() } }.controlSize(.small)
                }
            }
        case .missing:
            ghProblem("gh isn't installed", detail: "PR Queue does everything through the GitHub CLI.",
                      fix: "brew install gh && gh auth login")
        case .loggedOut(let why):
            ghProblem("gh isn't logged in", detail: why, fix: "gh auth login")
        }
    }

    private func ghProblem(_ title: String, detail: String, fix: String) -> some View {
        SettingsGroup(footer: "Run it in Terminal, then click Check again.") {
            SettingRow(title: title, detail: detail) { Pill(text: "Not connected", color: .red) }
            HStack(spacing: 8) {
                Text(fix).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(fix, forType: .string) }
                    .controlSize(.small)
                Button("Check again") { Task { await m.check() } }.controlSize(.small).buttonStyle(.borderedProminent)
            }
            .padding(14)
        }
    }

    private var notificationsPage: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsGroup {
                SettingRow(title: "Notifications", detail: notificationNote, divider: false) {
                    switch m.notifications {
                    case .authorized, .provisional, .ephemeral: Pill(text: "Allowed", color: .green)
                    case .denied:
                        Button("Open Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                        }.controlSize(.small)
                    default:
                        Button("Allow") { Task { await m.allowNotifications() } }.controlSize(.small).buttonStyle(.borderedProminent)
                    }
                }
            }
            SettingsGroup(title: "Tell me when", footer: "Banners have Open PR and Remove from queue buttons; click one to open the PR.") {
                SettingRow(title: "A queued PR is approved", icon: ("checkmark.seal.fill", .green)) { toggle(m.noteOn(.approved)) }
                SettingRow(title: "A PR is merged", icon: ("arrow.triangle.merge", .purple)) { toggle(m.noteOn(.merged)) }
                SettingRow(title: "A PR is paused", detail: "Conflict, draft, closed, a failed check, or changes requested.",
                           icon: ("pause.fill", .orange)) { toggle(m.noteOn(.paused)) }
                SettingRow(title: "A PR is ready but GitHub still blocks it", icon: ("exclamationmark.triangle.fill", .yellow)) {
                    toggle(m.noteOn(.blocked))
                }
                SettingRow(title: "One of your approved PRs is auto-added", icon: ("plus.circle.fill", .blue), divider: false) {
                    toggle(m.noteOn(.added))
                }
            }
        }
    }

    private var notificationNote: String {
        switch m.notifications {
        case .authorized, .provisional, .ephemeral: "Banners for approvals, merges and pauses."
        case .denied: "Turned off in System Settings. You won't hear about merges or pauses."
        default: "Allow them to hear about approvals, merges and pauses."
        }
    }

    private var aboutPage: some View {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "dev"
        return VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96)
                .shadow(color: Brand.b.opacity(0.4), radius: 18, y: 8)
            Text("PR Queue").font(.system(size: 22, weight: .bold))
            Pill(text: "Version \(version)", color: .secondary)
            Text("Keeps your queued PRs up to date and merges them\nwhen they're approved and CI passes.")
                .font(.system(size: 13)).multilineTextAlignment(.center).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("Check for Updates", action: m.checkUpdates)
                if let repo = info["PRQReleasesRepo"] as? String, let url = URL(string: "https://github.com/\(repo)") {
                    Link("Source on GitHub", destination: url)
                }
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }
}
