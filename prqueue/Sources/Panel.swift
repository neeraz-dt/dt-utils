import SwiftUI

// The panel under the menu bar icon: a banner, the queue by repo and branch, your PRs to add, merged today.
struct PanelView: View {
    @ObservedObject var c: MenuController
    @State private var showMine = false
    @State private var showMerged = false
    @State private var contentHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var motion: Animation? { reduceMotion ? nil : .snappy(duration: 0.2) }
    private var q: Queue { c.q }

    var body: some View {
        VStack(spacing: 0) {
            header.background(GeometryReader { g in Color.clear.onChange(of: g.size.height, initial: true) { headerHeight = $1 } })
            ScrollViewReader { scroll in ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    banner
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
            .onChange(of: c.selected) { if let s = $1 { scroll.scrollTo(s) } } }
            .modifier(AnimatedHeight(height: min(contentHeight, 560)) { c.contentResized(headerHeight + $0) })
            .onPreferenceChange(HeightKey.self) { h in
                withAnimation(c.settled ? motion : nil) { contentHeight = h }
            }
        }
        .frame(width: 420)
        .background(Theme.panel(q))
        .background(Glass())
        .clipShape(Theme.panelShape)
        .animation(motion, value: showMine)
        .animation(motion, value: showMerged)
        .animation(motion, value: q.foldedRepos)
        .animation(motion, value: q.entries.map(\.url))
        .animation(motion, value: q.adding)
        .animation(motion, value: q.notice?.id)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("PR Queue").font(.system(size: 13, weight: .semibold))
                subtitle.font(.system(size: 11)).lineLimit(1)
            }
            Spacer(minLength: 8)
            if q.started {   // before that, the Start banner explains what it does first
                IconButton(symbol: q.running ? "pause.fill" : "play.fill", help: q.running ? "Pause the queue (⌘P)" : "Resume the queue (⌘P)",
                           action: c.togglePause).keyboardShortcut("p")
            }
            IconButton(symbol: "arrow.clockwise", help: "Refresh (⌘R)", action: c.checkNow).keyboardShortcut("r")
            IconButton(symbol: "gearshape", help: "Settings (⌘,)", action: c.openSetup).keyboardShortcut(",")
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background {   // keys without a visible button; not in the row, where they'd take up spacing
            Group {
                Button("", action: c.hidePanel).keyboardShortcut(.cancelAction)
                Button("", action: c.quit).keyboardShortcut("q")
            }
            .opacity(0).accessibilityHidden(true)
        }
    }

    // Usually the status line. For a moment after a removal or a failed paste, what happened: here it covers
    // nothing and moves nothing.
    @ViewBuilder private var subtitle: some View {
        if let n = q.notice {
            HStack(spacing: 6) {
                Text(n.text).foregroundStyle(n.canUndo ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange)).help(n.text)
                if n.canUndo {
                    Button(action: q.undoRemove) {
                        HStack(spacing: 3) { Text("Undo").fontWeight(.semibold); Text("⌘Z").foregroundStyle(.secondary) }
                            .padding(.vertical, 6).contentShape(Rectangle())   // easier to hit than the text
                    }
                    .buttonStyle(.plain).padding(.vertical, -6).fixedSize()
                }
            }
            .onHover { q.holdNotice = $0 }
            .transition(.opacity)
        } else {
            Text(statusLine).foregroundStyle(.secondary).transition(.opacity)
        }
    }

    // Who gh acts as, and when GitHub was last checked.
    private var statusLine: String {
        let ago = q.lastChecked.map { Date().timeIntervalSince($0) < 5 ? "just now"
            : RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date()) } ?? "not yet"
        return "\(q.login ?? "gh") · checked \(ago)"
    }

    // MARK: Banner

    // One at a time, most urgent first. Paused comes before an update: nothing may hide that merging has stopped.
    @ViewBuilder private var banner: some View {
        if let p = q.ghProblem {
            Banner(symbol: "exclamationmark.octagon.fill", color: .red, title: p,
                   detail: p.contains("installed") ? "Run `brew install gh`, then `gh auth login`, in Terminal."
                                                   : "Run `gh auth login` in Terminal. Nothing updates or merges until then.") {
                Button("Check again", action: c.checkNow).controlSize(.small)
            }
        } else if !q.started, !q.repos.isEmpty {
            Banner(symbol: "arrow.triangle.merge", color: Brand.a, title: "Ready to merge for you",
                   detail: "Queued PRs get updated and merged as \(q.login ?? "you"), without asking again, once they're approved and CI passes.") {
                Button("Start") { q.running = true; c.checkNow() }.controlSize(.small).buttonStyle(.borderedProminent)
            }
        } else if q.started, !q.running {
            HStack(spacing: 6) {   // the play button in the header resumes
                Image(systemName: "pause.fill").foregroundStyle(.orange)
                Text("Paused").fontWeight(.semibold)
                Text("Checking, but not updating or merging").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .font(.system(size: 11.5))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.cardShape.fill(Color.orange.opacity(0.14)))
            .accessibilityElement(children: .combine)
        } else if let u = c.update {
            Banner(symbol: "arrow.down.circle.fill", color: Brand.a, title: "PR Queue \(u.version) is available",
                   detail: c.updating ? "Updating…" : "Updates in place if you installed with Homebrew.") {
                Button("Update", action: c.installUpdate).controlSize(.small).buttonStyle(.borderedProminent).disabled(c.updating)
            }
        } else if q.repos.isEmpty {
            Banner(symbol: "sparkles", color: .orange, title: "Finish setup", detail: "Pick the repos whose PRs you want listed.") {
                Button("Open Settings", action: c.openSetup).controlSize(.small).buttonStyle(.borderedProminent)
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
        if !q.adding.isEmpty {
            Card {
                ForEach(q.adding, id: \.self) { url in
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small).frame(width: 20, height: 20)
                        Text("Adding \(repoName(repoOf(url) ?? "")) #\(url.split(separator: "/").last ?? "")…")
                            .font(.system(size: 13)).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                }
            }
        }
        if q.entries.isEmpty && q.adding.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "tray").font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary)
                Text("Nothing queued").font(.system(size: 13, weight: .medium))
                Text("Paste or drop a PR link, or add one of yours.").font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 18)
        }
        // Repo, then target branch.
        ForEach(q.groups, id: \.key) { g in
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
                    ClearButton { q.dismiss(g.items) }
                        .help("Remove all \(g.items.count) from the queue. ⌘Z brings them back")
                        .accessibilityLabel("Clear \(repoName(g.items[0].repo)) \(g.items[0].base)")
                    Text("\(g.items.count)").font(.system(size: 11, weight: .medium)).foregroundStyle(.tertiary).monospacedDigit()
                }
                .padding(.horizontal, 4)
                Card { ReorderableRows(items: g.items, c: c, motion: motion) }
            }
        }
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

// Where a dragged row would land: it passes a neighbor once it covers half of it.
func dropIndex(_ heights: [CGFloat], from: Int, by dy: CGFloat) -> Int {
    var k = from, passed: CGFloat = 0
    let step = dy > 0 ? 1 : -1
    while heights.indices.contains(k + step), abs(dy) > passed + heights[k + step] / 2 {
        k += step; passed += heights[k]
    }
    return k
}

// PRs into one branch. Drag a row and it follows the pointer while the others make room.
// Not .draggable: that drags a copy, and the list only changes, all at once, on drop.
// ponytail: doesn't scroll a long list while dragging; ⌘↑ ⌘↓ do.
struct ReorderableRows: View {
    let items: [Entry]
    let c: MenuController
    let motion: Animation?
    @State private var heights: [String: CGFloat] = [:]
    @State private var dragged: String?
    @State private var dy: CGFloat = 0

    var body: some View {
        let hs = items.map { heights[$0.url] ?? 0 }
        let from = items.firstIndex { $0.url == dragged }
        let to = from.map { dropIndex(hs, from: $0, by: dy) }
        ForEach(Array(items.enumerated()), id: \.element.url) { n, e in
            let mine = n == from
            QueueRow(e: e, c: c)
                .background { if mine { RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.regularMaterial).shadow(color: .black.opacity(0.3), radius: 8, y: 3) } }
                .overlay(alignment: .bottom) { if n < items.count - 1 { Divider().padding(.leading, 40).opacity(from == nil ? 1 : 0) } }
                .background(GeometryReader { g in Color.clear.onChange(of: g.size.height, initial: true) { heights[e.url] = $1 } })
                .offset(y: mine ? dy : shift(n, from, to, hs))
                .animation(mine ? nil : motion, value: to)
                .zIndex(mine ? 1 : 0)
                .allowsHitTesting(from == nil || mine)
                .gesture(drag(e, n, hs))
        }
    }

    // How far row n steps aside.
    private func shift(_ n: Int, _ from: Int?, _ to: Int?, _ hs: [CGFloat]) -> CGFloat {
        guard let from, let to else { return 0 }
        if n > from && n <= to { return -hs[from] }
        if n < from && n >= to { return hs[from] }
        return 0
    }

    private func drag(_ e: Entry, _ n: Int, _ hs: [CGFloat]) -> some Gesture {
        // .global: the row moves under the pointer, so its own coordinates would make it jitter.
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { g in
                guard items.count > 1 else { return }
                dragged = e.url
                dy = min(max(g.translation.height, -hs[..<n].reduce(0, +)), hs[(n + 1)...].reduce(0, +))   // stay in the card
            }
            .onEnded { _ in
                guard dragged == e.url else { return }
                let to = dropIndex(hs, from: n, by: dy)
                withAnimation(motion) {
                    if to != n { c.q.move(e.url, onto: items[to]) }
                    dragged = nil; dy = 0
                }
            }
    }
}

struct QueueRow: View {
    let e: Entry
    @ObservedObject var c: MenuController   // observed: a row also shows things that aren't in its entry, like being picked
    @State private var hover = false

    // Only when a person has to look. Not while gh itself is broken: the banner covers that.
    private var why: String? { c.q.ghProblem == nil ? reason(e) : nil }
    private var picked: Bool { c.selected == e.url }
    private var otherMethod: MergeMethod? { c.q.method(e) == c.q.mergeMethod ? nil : c.q.method(e) }

    var body: some View {
        row
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(picked ? 0.14 : hover ? 0.06 : 0)).padding(3))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { c.open(e.url) }
        .help(helpText)
        .contextMenu { menu }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(e.title). \(why ?? detail). \(StatusMarks(review: e.review, ci: e.ci).words)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { c.open(e.url) }
        .accessibilityActions { menu }
    }

    @ViewBuilder private var menu: some View {
        Button("Open on GitHub") { c.open(e.url) }
        Button("Copy Link") { c.copy(e.url) }
        Button("Copy PR Number") { c.copyNumber(e.url) }
        Divider()
        Picker("Merge With", selection: Binding(get: { c.q.method(e) }, set: { c.q.setMethod(e, $0) })) {
            ForEach(c.q.allowedMethods(e.repo), id: \.self) { Text($0.label) }
        }
        .pickerStyle(.menu)
        if let up = c.q.neighbor(e, -1) { Button("Move Up") { c.q.move(e.url, onto: up) } }
        if let down = c.q.neighbor(e, 1) { Button("Move Down") { c.q.move(e.url, onto: down) } }
        Divider()
        Button("Remove from Queue") { c.q.dismiss(e) }
    }

    // One calm line: mark, title, number, and the merge method if it isn't the default. A second one only when
    // something needs you. Everything else is in the hover text and the right-click menu.
    private var row: some View {
        let t = splitTitle(e.title)
        return HStack(alignment: .center, spacing: 10) {
            StatusMarks(review: e.review, ci: e.ci)
            VStack(alignment: .leading, spacing: 1) {
                Text(t.text).font(.system(size: 13)).lineLimit(1)
                if let why { Text(why).font(.system(size: 11)).foregroundStyle(.orange).lineLimit(2) }
            }
            Spacer(minLength: 6)
            // Always takes its space, so nothing shifts under the pointer.
            RemoveIcon { c.q.dismiss(e) }.padding(.vertical, -4).opacity(hover ? 1 : 0).allowsHitTesting(hover)
            if let otherMethod { Text(otherMethod.short).font(.system(size: 11)).foregroundStyle(.secondary) }
            Text(t.number).font(.system(size: 11)).foregroundStyle(.tertiary).monospacedDigit()
        }
    }

    // Status in plain words, plus who approved or how long CI has run.
    private var detail: String {
        var parts = [e.status]
        if e.ci == "pending", let s = e.ciSince { parts.append("CI \(Int(Date().timeIntervalSince(s) / 60))m") }
        if let a = e.approvers, !a.isEmpty { parts.append("✓ \(a.joined(separator: ", "))") }
        if let otherMethod { parts.append("Merges with: \(otherMethod.label)") }
        return parts.joined(separator: " · ")
    }

    private var helpText: String {
        var lines = [e.title, detail]
        if let f = e.failedChecks, !f.isEmpty { lines.append("Failed: \(f.joined(separator: ", "))") }
        lines.append("Click to open on GitHub")
        return lines.joined(separator: "\n")
    }
}

struct MineRow: View {
    let pr: PRRef
    let queued: Bool
    @ObservedObject var c: MenuController   // observed: the menu follows the default merge method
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
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
            .accessibilityAction { c.open(pr.url) }
            .accessibilityActions { menu }
            Spacer()
            QueueToggle(queued: queued) { if queued { remove() } else { add() } }
        }
        .padding(.leading, 10)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(hover ? 0.06 : 0)).padding(2))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { c.open(pr.url) }
        .contextMenu { menu }
    }

    private func add(with how: MergeMethod? = nil) { Task { await c.q.add(pr, with: how) } }
    private func remove() { if let e = c.q.entries.first(where: { $0.url == pr.url }) { c.q.dismiss(e) } }

    @ViewBuilder private var menu: some View {
        if queued {
            Button("Remove from Queue", action: remove)
        } else {
            Button("Add to Queue") { add() }
            ForEach(c.q.otherMethods(pr.repo), id: \.self) { how in
                Button("Add with \(how.label)") { add(with: how) }
            }
        }
        Divider()
        Button("Open on GitHub") { c.open(pr.url) }
        Button("Copy Link") { c.copy(pr.url) }
    }
}

// Fills the row's right end: a click that misses it would open the PR instead.
// + adds, the tick removes. The tick turns into a minus when you point at it.
struct QueueToggle: View {
    let queued: Bool
    let action: () -> Void
    @State private var hover = false
    @State private var lastClick = Date.distantPast
    var body: some View {
        Button {
            // A double-click must not add and then remove.
            guard Date().timeIntervalSince(lastClick) > NSEvent.doubleClickInterval else { return }
            lastClick = Date()
            hover = false   // show the plain tick or plus until the pointer comes back
            action()
        } label: {
            Image(systemName: queued ? (hover ? "minus.circle.fill" : "checkmark.circle.fill") : "plus.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(queued ? AnyShapeStyle(hover ? Color.red : .green) : hover ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(width: 48).frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(queued ? "Queued. Click to remove" : "Add to queue").accessibilityLabel(queued ? "Remove from queue" : "Add to queue")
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
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
        .accessibilityAction { c.open(r.url) }
        .help("\(r.title)\nInto \(repoOf(r.url) ?? "") \(r.base)")
    }
}

// Approval dot over the CI mark, the same in every list.
struct StatusMarks: View {
    let review: String?, ci: String?
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ciIcon.font(.system(size: 17))
            // A different shape for each, not only a color.
            Image(systemName: reviewSymbol).font(.system(size: 9.5, weight: .bold))
                .symbolRenderingMode(.palette).foregroundStyle(.black, reviewColor)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)).padding(-1.5))
                .offset(x: 4, y: 4)
        }
        .frame(width: 20, height: 20)
        .help(words).accessibilityElement(children: .ignore).accessibilityLabel(words)
    }
    var words: String { "Review: \(reviewText). CI: \(ciText)." }
    private var reviewSymbol: String {
        switch review {
        case "APPROVED", "": "checkmark.circle.fill"
        case "CHANGES_REQUESTED": "xmark.circle.fill"
        case "REVIEW_REQUIRED": "ellipsis.circle.fill"
        default: "questionmark.circle.fill"
        }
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
        .help(help).accessibilityLabel(help)
    }
}

// Empties one queue. No question first: undo brings it all back.
struct ClearButton: View {
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Text("Clear").font(.system(size: 11, weight: .medium)).foregroundStyle(hover ? .primary : .secondary)
                .padding(.horizontal, 6).padding(.vertical, 4).contentShape(Rectangle())   // easier to hit than the text
        }
        .buttonStyle(.plain).padding(.vertical, -4)
        .onHover { hover = $0 }
    }
}

struct RemoveIcon: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
        .help("Remove from queue")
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
