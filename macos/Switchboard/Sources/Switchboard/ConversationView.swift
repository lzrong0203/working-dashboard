import SwiftUI

/// The conversation: a document-style transcript, collapsed tool calls, and a
/// permission (or question) card pinned above the composer.
struct ConversationView: View {
    @ObservedObject var chat: ChatSession
    @EnvironmentObject var store: Store
    @State private var reconnectNote: String?
    @State private var sentCount = 0

    var body: some View {
        VStack(spacing: 0) {
            ConversationHeader(title: chat.title, realm: chat.realm, profile: chat.profile.label, cwd: chat.cwd,
                               status: chat.phase.key, statusText: chat.phase.text) {
                if chat.phase == .working {
                    Button { chat.interrupt() } label: { Label("停止這一輪", systemImage: "stop.fill") }
                        .keyboardShortcut(".", modifiers: .command)
                        .help("中斷 Claude 正在做的事，對話保留（⌘.）")
                }
                Menu {
                    Button("結束並從清單移除") { store.closeChat(chat) }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel("更多")
            }
            Divider()
            MessageList(items: chat.items, streaming: chat.streaming, working: chat.phase == .working,
                        memoryKey: chat.conversation ?? "chat:\(chat.id)", followToken: sentCount)
            if let p = chat.permission {
                Group {
                    if p.rawTool == "AskUserQuestion" || p.tool == "AskUserQuestion" {
                        QuestionCard(permission: p, realm: chat.realm, answer: { chat.answerQuestions(id: p.id, $0) },
                                     skip: { chat.answer(id: p.id, allow: false, reason: "使用者沒有回答，請照你的判斷繼續或換個方式問。") })
                    } else {
                        PermissionCard(permission: p, realm: chat.realm,
                                       allow: { chat.answer(id: p.id, allow: true) },
                                       allowAlways: p.sessionSuggestions == nil ? nil : { chat.answer(id: p.id, allow: true, always: true) },
                                       deny: { chat.answer(id: p.id, allow: false, reason: $0) })
                    }
                }
                .padding([.horizontal, .top], 12)
                .id(p.id)
            }
            composer
        }
        // the composer isn't focused on appear: arrow keys stay with the sidebar
        // so you can move between sessions; click the box (or Tab) to type
        .onAppear { chat.unread = false }
    }

    @ViewBuilder private var composer: some View {
        if case .ended(let why) = chat.phase {
            if !chat.draft.isEmpty {
                Label("有一段還沒送出的字，按「重新接上」後會放回輸入框。", systemImage: "exclamationmark.bubble")
                    .sbFont(.caption1).foregroundStyle(.orange).padding(.horizontal, 12).padding(.top, 8)
            }
            HStack {
                Text(why).sbFont(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if let note = reconnectNote { Text(note).sbFont(.caption1).foregroundStyle(.red) }
                Button("重新接上") {
                    // through the same checks as any takeover (trust, account, not running elsewhere)
                    guard let sid = chat.sessionId else { return }
                    let t = Target(profile: chat.profile.label, realm: chat.realm, sessionId: sid, title: chat.title, cwd: chat.cwd,
                                   status: "stopped", recap: "", configDir: chat.profile.configDir)
                    Task { if case .failure(let e) = await store.takeOver(t, fork: false) { reconnectNote = e.localizedDescription } }
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(chat.sessionId == nil)
            }
            .padding(12)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: realmSymbol(chat.realm)).foregroundStyle(realmColor(chat.realm))
                    Text("傳給 \(store.state?.realmLabel(chat.realm) ?? chat.realm) · \(chat.profile.label) · \((chat.cwd as NSString).lastPathComponent)")
                }
                .sbFont(.caption1)
                .foregroundStyle(.secondary)
                if let q = chat.queued {
                    QueuedBanner(text: q, note: "這一輪結束就送") {
                        chat.queued = nil
                        chat.draft = chat.draft.isEmpty ? q : q + "\n" + chat.draft
                    }
                }
                HStack(alignment: .bottom, spacing: 8) {
                    PromptEditor(text: $chat.draft,
                                 placeholder: chat.phase == .working ? "Claude 還在工作，現在送出會排隊，這一輪結束就送"
                                     : "跟 Claude 說…（↩ 送出，⇧↩ 換行）",
                                 minHeight: 44, tint: realmColor(chat.realm), onSubmit: submit)
                        .frame(height: 76)
                    Button { submit() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)) }
                        .buttonStyle(.plain)
                        .foregroundStyle(canSend ? realmColor(chat.realm) : Color.secondary.opacity(0.4))
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!canSend)
                        .help(chat.phase == .working ? "排隊：這一輪結束就送（↩ 或 ⌘↩）" : "送出（↩ 或 ⌘↩）")
                        .accessibilityLabel("送出到\(store.state?.realmLabel(chat.realm) ?? chat.realm)")
                }
            }
            .padding(12)
        }
    }

    private var canSend: Bool { !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submit() {
        guard canSend else { return }
        chat.sendOrQueue(chat.draft)
        chat.draft = ""
        sentCount += 1
    }
}

/// A message waiting for the session to finish its turn, with a way to take it back.
struct QueuedBanner: View {
    let text: String
    let note: String
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock").foregroundStyle(.orange)
            Text("排隊中，\(note)：").foregroundStyle(.secondary)
            Text(text.replacingOccurrences(of: "\n", with: " ")).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            Button("取消，放回輸入框", action: cancel).controlSize(.small)
        }
        .sbFont(.caption1)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.10)))
        .accessibilityElement(children: .combine)
    }
}

struct ConversationHeader<Actions: View>: View {
    let title: String
    let realm: String
    let profile: String
    let cwd: String
    let status: String
    let statusText: String
    @ViewBuilder var actions: Actions
    @EnvironmentObject var store: Store

    var body: some View {
        HStack(spacing: 10) {
            RealmBadge(realm: realm, label: store.state?.realmLabel(realm) ?? realm)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).sbFont(.headline, weight: .semibold).lineLimit(1)
                Text("\(profile) · \((cwd as NSString).abbreviatingWithTildeInPath)")
                    .sbFont(.caption1).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(cwd)
            }
            Spacer()
            HStack(spacing: 4) {
                StatusGlyph(status: status)
                Text(statusText).sbFont(.caption1).foregroundStyle(.secondary).lineLimit(1)
            }
            actions
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(realmColor(realm).opacity(0.08))
        .overlay(alignment: .bottom) { Rectangle().fill(realmColor(realm)).frame(height: 2) }
    }
}

struct ScrollGeo: Equatable {
    var offset: CGFloat
    var content: CGFloat
    var container: CGFloat
}

/// Where each conversation was scrolled to, so leaving it and coming back
/// returns to the same place (kept while the app runs).
@MainActor enum ScrollMemory {
    struct Spot { var top: String?; var start: String?; var atBottom: Bool }
    static var spots: [String: Spot] = [:]
}

struct MessageList: View {
    let items: [ChatItem]
    var streaming: String = ""
    var working: Bool = false
    /// conversation key for ScrollMemory
    var memoryKey: String?
    /// bumped when you send something: jump to the bottom and follow again
    var followToken = 0
    /// following the newest output; only you scrolling up turns it off
    @State private var atBottom = true
    /// first row drawn; older rows sit behind a button. Pinned to a row (not
    /// "the last N"), so new output doesn't slide what you're reading.
    @State private var startId: String?
    /// top visible row, tracked for ScrollMemory
    @State private var topId: String?
    @State private var placed = false
    static let page = 150

    var body: some View {
        let results = Dictionary(items.filter { $0.kind == .toolResult }.map { ($0.tool, $0) }, uniquingKeysWith: { a, _ in a })
        let toolIds = Set(items.filter { $0.kind == .toolUse }.map(\.id))
        // a result is shown inside its tool call
        let rows = items.filter { !($0.kind == .toolResult && toolIds.contains($0.tool)) }
        // a pinned start that aged out of the buffer falls back to the oldest row
        // kept, not to the newest page (which could hide what you're reading)
        let start = startId.map { id in rows.firstIndex { $0.id == id } ?? 0 } ?? max(0, rows.count - Self.page)
        let visible = rows[start...]
        ScrollViewReader { proxy in
            ScrollView {
                // a plain VStack, not a lazy one: a lazy stack keeps re-estimating
                // the heights of long text rows and, with text selected, never
                // settles (main thread at 100%, spinning cursor)
                VStack(alignment: .leading, spacing: 12) {
                    if items.isEmpty && streaming.isEmpty && !working {
                        Text("還沒有對話內容。").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    if start > 0 {
                        Button("顯示更早的 \(min(Self.page, start)) 則") { startId = rows[max(0, start - Self.page)].id }
                            .buttonStyle(.link)
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(visible) { item in
                        ItemRow(item: item, result: item.kind == .toolUse ? results[item.id] : nil)
                    }
                    if !streaming.isEmpty {
                        AssistantText(text: streaming).opacity(0.85)
                    } else if working {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Claude 正在工作…").sbFont(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .scrollTargetLayout()
                .padding(16)
                .textSelection(.enabled)
            }
            // keeps the top row in place when earlier rows are added above, and reports it
            .scrollPosition(id: $topId, anchor: .top)
            // follow new output until you scroll up yourself; the view getting shorter
            // (a note under the composer) or the content growing doesn't count as leaving
            .onScrollGeometryChange(for: ScrollGeo.self) { g in
                ScrollGeo(offset: g.contentOffset.y, content: g.contentSize.height, container: g.containerSize.height)
            } action: { old, new in
                if new.offset + new.container >= new.content - 40 {
                    atBottom = true
                } else if new.offset < old.offset - 0.5 && new.content >= old.content - 0.5 {
                    atBottom = false  // moved up without the content shrinking: that's you
                } else if atBottom {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    Button { proxy.scrollTo("bottom", anchor: .bottom) } label: { Label("新訊息", systemImage: "arrow.down") }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .padding(12)
                }
            }
            .onAppear { place(rows, proxy) }
            // the last row, not the count: a long transcript keeps a fixed number of rows
            .onChange(of: items.last?.id) {
                guard placed else { place(rows, proxy); return }
                guard atBottom else { return }
                // following along at the bottom: don't let the drawn rows grow without limit
                if rows.count - start > 2 * Self.page { startId = rows[rows.count - Self.page].id }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: streaming.count / 200) { if atBottom { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: followToken) {
                atBottom = true
                if rows.count - start > 2 * Self.page { startId = rows[max(0, rows.count - Self.page)].id }
                DispatchQueue.main.async { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: topId) { remember() }
            .onChange(of: atBottom) { remember() }
        }
    }

    /// First time there are rows: back to where you were, or the newest page.
    private func place(_ rows: [ChatItem], _ proxy: ScrollViewProxy) {
        guard !placed, !rows.isEmpty else { return }
        placed = true
        if let key = memoryKey, let spot = ScrollMemory.spots[key], !spot.atBottom,
           let top = spot.top, let topIndex = rows.firstIndex(where: { $0.id == top }) {
            let saved = spot.start.flatMap { s in rows.firstIndex { $0.id == s } } ?? topIndex
            startId = rows[min(saved, topIndex)].id
            atBottom = false
            DispatchQueue.main.async { proxy.scrollTo(top, anchor: .top) }
        } else {
            startId = rows[max(0, rows.count - Self.page)].id
            DispatchQueue.main.async { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private func remember() {
        guard placed, let key = memoryKey else { return }
        ScrollMemory.spots[key] = .init(top: topId, start: startId, atBottom: atBottom)
    }
}

struct ItemRow: View {
    let item: ChatItem
    var result: ChatItem?

    var body: some View {
        switch item.kind {
        case .user:
            VStack(alignment: .leading, spacing: 4) {
                Text("你").sbFont(.caption1, weight: .bold).foregroundStyle(.secondary)
                Text(item.text)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.10)))
            .accessibilityElement(children: .combine)
        case .assistant:
            AssistantText(text: item.text)
        case .toolUse:
            ToolRow(item: item, result: result)
        case .toolResult:
            ToolRow(item: ChatItem(id: item.id, kind: .toolUse, text: "工具結果", tool: ""), result: item)
        case .notice:
            Text(item.text).sbFont(.caption1).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        case .error:
            Label(item.text, systemImage: "exclamationmark.triangle.fill").sbFont(.callout).foregroundStyle(.red)
        }
    }
}

struct AssistantText: View {
    let text: String

    var body: some View { MarkdownText(text: text) }
}

struct ToolRow: View {
    let item: ChatItem
    var result: ChatItem?
    @State private var open: Bool

    init(item: ChatItem, result: ChatItem?) {
        self.item = item
        self.result = result
        // failures start expanded: they're what you need to see
        _open = State(initialValue: result?.isError == true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").sbFont(.caption2).frame(width: 10)
                    Image(systemName: icon).sbFont(.caption1).foregroundStyle(.secondary)
                    Text(item.text).sbFont(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if result?.isError == true {
                        Label("失敗", systemImage: "xmark.octagon.fill").sbFont(.caption1).foregroundStyle(.red)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(item.tool) 工具：\(item.text)\(result?.isError == true ? "，失敗" : "")，\(open ? "收合" : "展開")")
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    if !item.detail.isEmpty { CodeBlock(text: item.detail) }
                    if let r = result, !r.text.isEmpty { CodeBlock(text: r.text, error: r.isError) }
                }
                .padding(.leading, 22)
            }
        }
    }

    private var icon: String {
        switch item.tool {
        case "Bash": return "terminal"
        case "Read": return "doc.text"
        case "Write", "Edit", "MultiEdit": return "pencil"
        case "Grep", "Glob": return "magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "Agent", "Task": return "person.2"
        default: return "wrench.and.screwdriver"
        }
    }
}

struct CodeBlock: View {
    let text: String
    var error = false
    @State private var all = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // expanded, it scrolls both ways inside a fixed height (the full text can be long)
            ScrollView(all ? [.horizontal, .vertical] : .horizontal) {
                Text(all || text.count <= 3000 ? text : String(text.prefix(3000)) + "\n…")
                    .sbFont(.caption1, design: .monospaced)
                    .foregroundStyle(error ? .red : .primary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: all ? 420 : nil)
            if text.count > 3000 {
                Button(all ? "收起" : "顯示全部（\(text.count) 字）") { all.toggle() }.buttonStyle(.link).sbFont(.caption1).padding([.leading, .bottom], 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
    }
}

/// Permission request. Guarded against approving by accident: no Return
/// shortcut on 允許, and the buttons arm only after the card has been visible
/// for a moment (a click that just focuses the window can't approve).
struct PermissionCard: View {
    let permission: ChatSession.Permission
    let realm: String
    let allow: () -> Void
    let allowAlways: (() -> Void)?
    let deny: (String) -> Void
    @EnvironmentObject var store: Store
    @State private var armed = false
    @State private var reason = ""
    @State private var showDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("需要你允許：\(permission.tool)").sbFont(.headline, weight: .semibold)
                RealmBadge(realm: realm, label: store.state?.realmLabel(realm) ?? realm, compact: true)
                Spacer()
                if !permission.detail.isEmpty {
                    Button(showDetail ? "收起細節" : "看細節") { showDetail.toggle() }.buttonStyle(.link).sbFont(.caption1)
                }
            }
            Text(permission.summary).sbFont(.callout)
            if let command {
                CodeBlock(text: command)  // the exact command, never truncated away
            }
            if showDetail {
                CodeBlock(text: permission.detail)  // every field that "允許" will approve
            }
            HStack(spacing: 8) {
                TextField("拒絕的理由（選填，會轉告 Claude）", text: $reason)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                Button("拒絕") { deny(reason) }
                Spacer()
                if let allowAlways {
                    Button("這段對話都允許", action: allowAlways)
                        .help("同類動作在這段對話裡不再詢問")
                }
                Button("允許一次", action: allow)
                    .buttonStyle(.borderedProminent)
                    .tint(realmColor(realm))
            }
            .disabled(!armed)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.6)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("權限請求：\(permission.summary)")
        .task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            armed = true
        }
    }

    private var command: String? {
        guard permission.rawTool == "Bash" || permission.tool == "Bash", let c = permission.input["command"] as? String, !c.isEmpty else { return nil }
        return c
    }
}

/// Claude asking you something (AskUserQuestion): native choices instead of allow/deny.
struct QuestionCard: View {
    let permission: ChatSession.Permission
    let realm: String
    let answer: ([String: String]) -> Void
    let skip: () -> Void
    @State private var picks: [String: Set<String>] = [:]
    @State private var other: [String: String] = [:]

    private struct Q: Identifiable {
        var id: String { text }
        var text: String
        var multi: Bool
        var options: [(label: String, note: String)]
    }

    private var questions: [Q] {
        (permission.input["questions"] as? [[String: Any]] ?? []).map { q in
            Q(text: q["question"] as? String ?? "",
              multi: q["multiSelect"] as? Bool ?? false,
              options: (q["options"] as? [[String: Any]] ?? []).map { ($0["label"] as? String ?? "", $0["description"] as? String ?? "") })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Claude 想問你", systemImage: "questionmark.bubble.fill").sbFont(.headline, weight: .semibold).foregroundStyle(realmColor(realm))
            ForEach(questions) { q in
                VStack(alignment: .leading, spacing: 6) {
                    Text(q.text).sbFont(.callout, weight: .bold)
                    ForEach(q.options, id: \.label) { o in
                        let on = picks[q.text, default: []].contains(o.label)
                        Button { toggle(q, o.label) } label: {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: on ? (q.multi ? "checkmark.square.fill" : "largecircle.fill.circle") : (q.multi ? "square" : "circle"))
                                    .foregroundStyle(on ? realmColor(realm) : .secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(o.label)
                                    if !o.note.isEmpty { Text(o.note).sbFont(.caption1).foregroundStyle(.secondary) }
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                    TextField("其他（自己寫）", text: Binding(get: { other[q.text, default: ""] }, set: { v in
                        other[q.text] = v
                        if !q.multi && !v.isEmpty { picks[q.text] = [] }  // single choice: typed answer replaces the pick
                    }))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 360)
                }
            }
            HStack {
                Button("不回答", action: skip)
                Spacer()
                Button("送出回答") { answer(collected) }
                    .buttonStyle(.borderedProminent)
                    .tint(realmColor(realm))
                    .disabled(questions.contains { (collected[$0.text] ?? "").isEmpty })
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(realmColor(realm).opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(realmColor(realm).opacity(0.5)))
    }

    private var collected: [String: String] {
        var out: [String: String] = [:]
        for q in questions {
            var labels = q.options.map(\.label).filter { picks[q.text, default: []].contains($0) }
            let typed = other[q.text, default: ""].trimmingCharacters(in: .whitespaces)
            if !typed.isEmpty { labels.append(typed) }
            out[q.text] = labels.joined(separator: ", ")
        }
        return out
    }

    private func toggle(_ q: Q, _ label: String) {
        var set = picks[q.text, default: []]
        if q.multi {
            if set.contains(label) { set.remove(label) } else { set.insert(label) }
        } else {
            set = [label]
            other[q.text] = ""
        }
        picks[q.text] = set
    }
}
