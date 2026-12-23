import SwiftUI

// The panel under the menu bar icon: banners, the queue by repo and branch, your PRs to add, merged today.
struct PanelView: View {
    @ObservedObject var c: MenuController
    @State private var showMine = false
    @State private var showMerged = false
    @State private var contentHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    private var q: Queue { c.q }

    var body: some View {
        VStack(spacing: 0) {
            header.background(GeometryReader { g in Color.clear.onChange(of: g.size.height, initial: true) { headerHeight = $1 } })
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    banners
                    addBar
                    if showMine { mine }
                    queue
                    merged
                }
                .padding([.horizontal, .bottom], 12)
                .dropDestination(for: String.self) { items, _ in
                    guard let s = items.first else { return false }
                    Task { await q.add(s) }
                    return true
                }
                .background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
            }
            .modifier(AnimatedHeight(height: min(contentHeight, 560)) { c.contentResized(headerHeight + $0) })
            .onPreferenceChange(HeightKey.self) { h in
                withAnimation(c.settled ? .snappy(duration: 0.2) : nil) { contentHeight = h }
            }
        }
        .frame(width: 420)
        .background(Theme.panel(q))
        .background(Glass())
        .clipShape(Theme.panelShape)
        .animation(.snappy(duration: 0.2), value: showMine)
        .animation(.snappy(duration: 0.2), value: showMerged)
        .animation(.snappy(duration: 0.2), value: q.foldedRepos)
        .animation(.snappy(duration: 0.2), value: q.entries.map(\.url))
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("PR Queue").font(.system(size: 13, weight: .semibold))
                Text(statusLine).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            IconButton(symbol: "arrow.clockwise", help: "Refresh (⌘R)", action: c.checkNow).keyboardShortcut("r")
            IconButton(symbol: "gearshape", help: "Settings (⌘,)", action: c.openSetup).keyboardShortcut(",")
            IconButton(symbol: "power", help: "Quit (⌘Q)", action: c.quit).keyboardShortcut("q")
            Button("", action: c.hidePanel).keyboardShortcut(.cancelAction).frame(width: 0).opacity(0)   // Esc closes
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    // Who gh acts as, and when GitHub was last checked.
    private var statusLine: String {
        let ago = q.lastChecked.map { Date().timeIntervalSince($0) < 5 ? "just now"
            : RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date()) } ?? "not yet"
        return "\(q.login ?? "gh") · checked \(ago)"
    }

    // MARK: Banners

    @ViewBuilder private var banners: some View {
        if let p = q.ghProblem {
            Banner(symbol: "exclamationmark.octagon.fill", color: .red, title: p,
                   detail: p.contains("installed") ? "Run `brew install gh`, then `gh auth login`, in Terminal."
                                                   : "Run `gh auth login` in Terminal. Nothing updates or merges until then.") {
                Button("Check again", action: c.checkNow).controlSize(.small)
            }
        }
        if q.repos.isEmpty {
            Banner(symbol: "sparkles", color: .orange, title: "Finish setup", detail: "Pick the repos whose PRs you want listed.") {
                Button("Open Settings", action: c.openSetup).controlSize(.small).buttonStyle(.borderedProminent)
            }
        }
        if !q.started {
            if !q.repos.isEmpty {
                Banner(symbol: "arrow.triangle.merge", color: Brand.a, title: "Ready to merge for you",
                       detail: "Queued PRs get updated and merged as \(q.login ?? "you"), without asking again, once they're approved and CI passes.") {
                    Button("Start") { q.running = true; c.checkNow() }.controlSize(.small).buttonStyle(.borderedProminent)
                }
            }
        } else if !q.running {
            Banner(symbol: "pause.circle.fill", color: .orange, title: "Paused", detail: "Checking, but not updating or merging.") {
                Button("Resume") { q.running = true; c.checkNow() }.controlSize(.small)
            }
        }
        if let u = c.update {
            Banner(symbol: "arrow.down.circle.fill", color: Brand.a, title: "PR Queue \(u.version) is available",
                   detail: c.updating ? "Updating…" : "Updates in place if you installed with Homebrew.") {
                Button("Update", action: c.installUpdate).controlSize(.small).buttonStyle(.borderedProminent).disabled(c.updating)
            }
        }
    }

    // MARK: Add

    private var addBar: some View {
        HStack(spacing: 8) {
            PillButton(symbol: "doc.on.clipboard", title: "Paste PR link", action: c.addFromClipboard)
                .help("Adds the PR link on your clipboard")
            PillButton(symbol: showMine ? "chevron.up" : "plus", title: "Your PRs", on: showMine) { showMine.toggle() }
            Spacer()
        }
    }

    // Your open PRs in your repos. Click + to queue one; anyone else's PR goes in by link.
    @ViewBuilder private var mine: some View {
        let queued = Set(q.entries.map(\.url))
        Card {
            if q.repos.isEmpty {
                GreyNote(text: "No repos yet. Pick them in Settings.")
            } else if q.mine.isEmpty {
                GreyNote(text: q.browseLoaded ? "No open PRs in your repos." : "Loading…")
            }
            ForEach(q.repos.filter { r in q.mine.contains { $0.repo.lowercased() == r.lowercased() } }, id: \.self) { r in
                let prs = q.mine.filter { $0.repo.lowercased() == r.lowercased() }
                let folded = q.foldedRepos.contains(r)
                RepoFold(name: repoName(r), count: prs.count, folded: folded) {
                    if folded { q.foldedRepos.remove(r) } else { q.foldedRepos.insert(r) }
                }
                if !folded {
                    ForEach(prs, id: \.url) { pr in MineRow(pr: pr, queued: queued.contains(pr.url), c: c) }
                }
            }
        }
    }

    // MARK: Queue

    @ViewBuilder private var queue: some View {
        if q.entries.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "tray").font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary)
                Text("Nothing queued").font(.system(size: 13, weight: .medium))
                Text("Paste or drop a PR link, or add one of yours.").font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 18)
        }
        // Repo, then target branch.
        ForEach(groups, id: \.key) { g in
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(repoName(g.items[0].repo)).font(.system(size: 11.5, weight: .semibold))
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
                    Text(g.items[0].base).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
                    if q.keepOrder.contains(g.key) {
                        Image(systemName: "list.number").font(.system(size: 10)).foregroundStyle(.secondary)
                            .help("Keep order: merges strictly in list order")
                    }
                    Spacer()
                    Text("\(g.items.count)").font(.system(size: 11, weight: .medium)).foregroundStyle(.tertiary).monospacedDigit()
                }
                .padding(.horizontal, 4)
                Card {
                    ForEach(Array(g.items.enumerated()), id: \.element.url) { n, e in
                        QueueRow(e: e, c: c)
                        if n < g.items.count - 1 { Divider().padding(.leading, 40) }
                    }
                }
            }
        }
    }

    private var groups: [(key: String, items: [Entry])] {
        Dictionary(grouping: q.entries, by: \.branchKey).map { ($0.key, $0.value) }.sorted { $0.key < $1.key }
    }

    // MARK: Merged today

    @ViewBuilder private var merged: some View {
        let today = q.merged.filter { Calendar.current.isDateInToday($0.at) }
        if !today.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Button { showMerged.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Merged today").font(.system(size: 11.5, weight: .semibold))
                        Text("\(today.count)").font(.system(size: 11, weight: .medium)).foregroundStyle(.tertiary)
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(showMerged ? 90 : 0))
                    }
                    .padding(.horizontal, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showMerged {
                    Card {
                        ForEach(today.reversed(), id: \.url) { r in MergedRow(r: r, c: c) }
                    }
                }
            }
        }
    }
}

// A fixed height that reports every step of its animation. (A GeometryReader only sees the final one.)
private struct AnimatedHeight: ViewModifier, Animatable {
    var height: CGFloat
    let onStep: (CGFloat) -> Void
    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }
    func body(content: Content) -> some View {
        content.frame(height: height).onChange(of: height) { onStep($1) }
    }
}

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Rows

// Drops the "ENG-123(fix): " prefix and splits "#6912 Title" into number and title.
func splitTitle(_ title: String) -> (number: String, text: String) {
    let t = title.replacingOccurrences(of: #"^(#\d+) [A-Z]+-\d+\([a-z]+\): "#, with: "$1 ", options: .regularExpression)
    guard t.hasPrefix("#"), let space = t.firstIndex(of: " ") else { return ("", t) }
    return (String(t[..<space]), String(t[t.index(after: space)...]))
}

struct QueueRow: View {
    let e: Entry
    let c: MenuController
    @State private var hover = false
    @State private var dropOver = false

    // ⚠ only when a person has to look; the reason is in the hover text. Not while gh itself is broken:
    // the banner covers that.
    private var needsLook: Bool {
        c.q.ghProblem == nil && ["conflict", "draft", "closed", "error", "blocked: unknown", "dropped"].contains { e.status.hasPrefix($0) }
    }

    var body: some View {
        row
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(hover ? 0.06 : 0)).padding(3))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Brand.a, lineWidth: 2).padding(3).opacity(dropOver ? 1 : 0))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { c.open(e.url) }
        // Drag a row onto another in its line to take its place. Text from elsewhere (a PR link) is added.
        .draggable(e.url)
        .dropDestination(for: String.self) { items, _ in
            guard let s = items.first else { return false }
            if c.q.entries.contains(where: { $0.url == s }) { c.q.move(s, onto: e) } else { Task { await c.q.add(s) } }
            return true
        } isTargeted: { dropOver = $0 }
        .help(helpText)
    }

    // One calm line: mark, title, number. The merge pill shows only when this PR differs from the default (or on
    // hover); an orange icon when something needs you. The reason and everything else are in the hover text.
    private var row: some View {
        let t = splitTitle(e.title)
        return HStack(alignment: .center, spacing: 10) {
            StatusMarks(review: e.review, ci: e.ci)
            Text(t.text).font(.system(size: 13)).lineLimit(1)
            Spacer(minLength: 6)
            if hover {
                HStack(spacing: 2) {
                    RowIcon(symbol: "doc.on.doc", help: "Copy PR number") { c.copyNumber(e.url) }
                    RowIcon(symbol: "xmark", help: "Remove from queue") { c.q.dismiss(e) }
                }
            } else {
                if e.paused || needsLook {
                    Image(systemName: e.paused ? "pause.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 10)).foregroundStyle(.orange)
                }
                Text(t.number).font(.system(size: 11)).foregroundStyle(.tertiary).monospacedDigit()
            }
            if hover || c.q.method(e) != c.q.mergeMethod { MethodPill(e: e, q: c.q) }
        }
    }

    // Status in plain words, plus who approved or how long CI has run.
    private var detail: String {
        var parts = [e.status]
        if e.ci == "pending", let s = e.ciSince { parts.append("CI \(Int(Date().timeIntervalSince(s) / 60))m") }
        if let a = e.approvers, !a.isEmpty { parts.append("✓ \(a.joined(separator: ", "))") }
        return parts.joined(separator: " · ")
    }

    private var helpText: String {
        var lines = [e.title, detail]
        if let f = e.failedChecks, !f.isEmpty { lines.append("Failed: \(f.joined(separator: ", "))") }
        lines.append("Click to open on GitHub")
        return lines.joined(separator: "\n")
    }
}

// Click to switch this PR to the next merge method its repo allows. Tinted when it differs from the default.
struct MethodPill: View {
    let e: Entry
    let q: Queue
    var body: some View {
        let how = q.method(e)
        let custom = how != q.mergeMethod
        Button { q.nextMethod(e) } label: {
            Text(how.short)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(custom ? Color.white : Color.secondary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(custom ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Color.primary.opacity(0.08))))
        }
        .buttonStyle(.plain)
        .help("Merges with: \(how.label)\(custom ? "" : " (default)"). Click to switch for this PR.")
    }
}

struct MineRow: View {
    let pr: PRRef
    let queued: Bool
    let c: MenuController
    @State private var hover = false
    var body: some View {
        let t = splitTitle("#\(pr.number) \(pr.title)")
        HStack(spacing: 10) {
            StatusMarks(review: pr.reviewDecision ?? "", ci: pr.ci)
            VStack(alignment: .leading, spacing: 1) {
                Text(t.text).font(.system(size: 12.5)).lineLimit(1)
                Text(t.number + (pr.isDraft ? " · draft" : "") + (pr.baseRefName.map { " · into \($0)" } ?? ""))
                    .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            if queued {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 18)).foregroundStyle(.green)
                    .frame(width: AddButton.width).help("Queued")
            } else {
                AddButton { Task { await c.q.add(pr) } }
            }
        }
        .padding(.leading, 10)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(hover ? 0.06 : 0)).padding(2))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { c.open(pr.url) }
    }
}

// Fills the row's right end: a click that misses it would open the PR instead.
struct AddButton: View {
    static let width: CGFloat = 48
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: "plus.circle.fill").font(.system(size: 20))
                .foregroundStyle(hover ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(width: Self.width).frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Add to queue").accessibilityLabel("Add to queue")
    }
}

struct MergedRow: View {
    let r: Merged
    let c: MenuController
    var body: some View {
        HStack(spacing: 10) {
            Text(r.at, style: .time).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().frame(width: 58, alignment: .leading)
            Text(splitTitle(r.title).text).font(.system(size: 12.5)).lineLimit(1)
            Spacer()
            if !r.byApp { Text("on GitHub").font(.system(size: 10.5)).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { c.open(r.url) }
        .help("\(r.title)\nInto \(repoOf(r.url) ?? "") \(r.base)")
    }
}

// Approval dot over the CI mark, the same in every list.
struct StatusMarks: View {
    let review: String?, ci: String?
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ciIcon.font(.system(size: 17))
            Circle().fill(reviewColor).frame(width: 8, height: 8)
                .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                .offset(x: 2, y: 2)
        }
        .frame(width: 20, height: 20)
        .help("Review: \(reviewText). CI: \(ciText).")
    }
    @ViewBuilder private var ciIcon: some View {
        switch ci {
        case "pass": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "fail": Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case "pending": Image(systemName: "clock.fill").foregroundStyle(.yellow)
        default: Image(systemName: "circle.dashed").foregroundStyle(.tertiary)
        }
    }
    private var reviewColor: Color {
        switch review {
        case "APPROVED", "": .green
        case "CHANGES_REQUESTED": .red
        case "REVIEW_REQUIRED": .yellow
        default: .gray
        }
    }
    private var reviewText: String {
        ["APPROVED": "approved", "CHANGES_REQUESTED": "changes requested", "REVIEW_REQUIRED": "waiting", "": "not required"][review ?? "?"] ?? "unknown"
    }
    private var ciText: String { ["pass": "passed", "fail": "failed", "pending": "running"][ci ?? "?"] ?? "unknown" }
}

// MARK: - Look

// Same look as the ytm-menubar popup: borderless cards on Liquid Glass, near black in dark mode.
enum Theme {
    static let panelShape = RoundedRectangle(cornerRadius: 18, style: .continuous)
    static let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
    static let card = pair(light: .white.withAlphaComponent(0.55), dark: .white.withAlphaComponent(0.08))
    // Painted over the glass, which is mid-grey in dark mode; its own tint is only a hint and can't go this dark.
    @MainActor static func panel(_ q: Queue) -> Color {
        pair(light: .white.withAlphaComponent(q.lightness), dark: .black.withAlphaComponent(q.darkness))
    }

    private static func pair(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
}

// Liquid Glass on macOS 26 and later, a blur before that.
struct Glass: View {
    var body: some View {
        if #available(macOS 26, *) {
            Color.clear.glassEffect(.regular, in: Theme.panelShape)
        } else {
            Blur(material: .popover)
        }
    }
}

// MARK: - Small parts

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.vertical, 2)
            .background(Theme.cardShape.fill(Theme.card))
    }
}

struct Banner<Trailing: View>: View {
    let symbol: String, color: Color, title: String, detail: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(.init(detail)).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(10)
        .background(Theme.cardShape.fill(color.opacity(0.14)))
    }
}

struct PillButton: View {
    let symbol: String, title: String
    var on = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(on ? 0.14 : hover ? 0.1 : 0.06)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct IconButton: View {
    let symbol: String, help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hover ? 0.1 : 0)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

struct RowIcon: View {
    let symbol: String, help: String
    var enabled = true
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? .secondary : .quaternary)
        .disabled(!enabled)
        .help(help)
    }
}

// A repo's heading in Your PRs. Click anywhere on it to fold or unfold its PRs.
struct RepoFold: View {
    let name: String, count: Int, folded: Bool
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(folded ? 0 : 90))
                Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(hover ? .primary : .secondary)
                Spacer()
                Text("\(count)").font(.system(size: 11, weight: .medium)).foregroundStyle(.tertiary).monospacedDigit()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityValue(folded ? "Collapsed" : "Expanded")
    }
}

struct GreyNote: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).padding(10)
    }
}
