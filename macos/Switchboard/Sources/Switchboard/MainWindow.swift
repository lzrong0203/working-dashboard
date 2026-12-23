import SwiftUI

/// The main window: every session on the left (needs-you first, then by realm),
/// the selected conversation on the right.
struct MainWindow: View {
    @EnvironmentObject var store: Store
    @Environment(\.openWindow) private var openWindow
    @State private var showDispatch = false

    var body: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 380)
        } detail: {
            DetailPane(showDispatch: $showDispatch)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { showDispatch = true } label: { Label("派新工作", systemImage: "plus") }
                    .keyboardShortcut("n")
                    .help("派新工作（⌘N）")
                if !(store.state?.views.isEmpty ?? true) {
                    Button { openWindow(id: "board") } label: { Label("看板", systemImage: "rectangle.grid.2x2") }
                        .help("打開看板")
                }
                Button { store.selectNextNeedingYou() } label: { Label("下一個需要你的", systemImage: "exclamationmark.circle") }
                    .help("跳到下一個需要你的 session（⌘J）")
                    .disabled(store.waitingCount == 0)
                Button { store.refresh() } label: { Label("重新整理", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r")
                    .help("重新整理（⌘R）")
            }
        }
        .sheet(isPresented: $showDispatch) {
            DispatchView(onDone: { showDispatch = false }).environmentObject(store)
        }
        .frame(minWidth: 920, minHeight: 600)
        .navigationTitle("總機")
        .sbScaled(store.fontScale)
    }
}

// MARK: sidebar

struct Sidebar: View {
    @EnvironmentObject var store: Store
    @ObservedObject private var outbox = TerminalOutbox.shared

    /// Unsent messages whose session is gone from every list (e.g. a remote row
    /// that disappeared): still here to copy or throw away.
    private var orphans: [(key: String, text: String)] {
        let host = store.state?.host ?? ""
        let shown = Set(((store.state?.sessions ?? []) + store.remote).map(\.outboxKey) + store.parked.map { "\(host)|\($0.id)" })
        return outbox.unsent.filter { !shown.contains($0.key) }.map { ($0.key, $0.value) }.sorted { $0.key < $1.key }
    }

    var body: some View {
        List(selection: $store.selection) {
            if store.demo {
                Label("示範模式：資料是假的，動作不會執行", systemImage: "theatermasks")
                    .sbFont(.caption1).foregroundStyle(.secondary)
                    .selectionDisabled()
            }
            if let e = store.error {
                Label(e, systemImage: "exclamationmark.triangle.fill").sbFont(.caption1).foregroundStyle(.red)
                    .selectionDisabled()
            }
            if store.waitingCount > 0 {
                Section {
                    ForEach(store.chatsNeedingYou) { c in ChatRow(chat: c, showRealm: true).tag("chat:\(c.id)") }
                    ForEach(store.waiting) { s in SessionRowView(session: s, showRealm: true).tag("conv:\(s.conversation)") }
                    ForEach(store.remoteWaiting) { s in RemoteRow(session: s, showRealm: true).tag("remote:\(s.remoteId)") }
                } header: {
                    Label("需要你（\(store.waitingCount)）", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
                }
            }
            if !orphans.isEmpty {
                Section("沒送出的訊息") {
                    ForEach(orphans, id: \.key) { o in
                        HStack(spacing: 6) {
                            Text(o.text.replacingOccurrences(of: "\n", with: " ")).lineLimit(2).sbFont(.caption1)
                            Spacer(minLength: 2)
                            Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(o.text, forType: .string) } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless).help("複製")
                            Button { outbox.dropUnsent(o.key) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).help("丟掉")
                        }
                        .help("它的 session 已經不在了：\(o.key.split(separator: "|").first.map(String.init) ?? "")")
                        .selectionDisabled()
                    }
                }
            }
            ForEach(store.allRealms, id: \.self) { realm in
                let groups = store.hostGroups(realm)
                Section(isExpanded: expanded("realm:\(realm)")) {
                    ForEach(groups) { g in
                        HostHeader(group: g, collapsed: store.isCollapsed(g.id)) { store.toggleCollapsed(g.id) }
                        if !store.isCollapsed(g.id) {
                            ForEach(g.chats) { c in ChatRow(chat: c).tag("chat:\(c.id)") }
                            if g.local {
                                ForEach(g.sessions) { s in SessionRowView(session: s).tag("conv:\(s.conversation)") }
                            } else {
                                ForEach(g.sessions) { s in RemoteRow(session: s).tag("remote:\(s.remoteId)") }
                            }
                        }
                    }
                    if groups.isEmpty {
                        Text("沒有 session").sbFont(.caption1).foregroundStyle(.tertiary).selectionDisabled()
                    }
                } header: {
                    HStack(spacing: 6) {
                        RealmBadge(realm: realm, label: store.state?.realmLabel(realm) ?? realm, compact: true)
                        Text("\(groups.reduce(0) { $0 + $1.count })").foregroundStyle(.secondary)
                    }
                }
            }
            if !store.parked.isEmpty {
                Section("最近結束", isExpanded: expanded("parked")) {
                    ForEach(store.parked) { p in
                        HStack(spacing: 8) {
                            StatusGlyph(status: "stopped")
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.title).lineLimit(1)
                                Text("\(p.folderName) · \(p.stoppedAt.map(relativeTime) ?? "")").sbFont(.caption1).foregroundStyle(.secondary)
                            }
                        }
                        .tag("parked:\(p.id)")
                    }
                }
            }
            if !store.scratchSessions.isEmpty || !store.scratchRemote.isEmpty {
                Section(isExpanded: $store.showScratch) {
                    ForEach(store.scratchSessions) { s in SessionRowView(session: s, showRealm: true).tag("conv:\(s.conversation)") }
                    ForEach(store.scratchRemote) { s in RemoteRow(session: s, showRealm: true).tag("remote:\(s.remoteId)") }
                } header: {
                    Text("臨時 session（\(store.scratchSessions.count + store.scratchRemote.count)）")
                        .help("在暫存資料夾裡開的 session（測試、其他 session 叫出來的一次性 agent）：收在這裡，不進「需要你」，也不發通知")
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func expanded(_ key: String) -> Binding<Bool> {
        Binding(get: { !store.isCollapsed(key) }, set: { open in
            if open { store.collapsed.remove(key) } else { store.collapsed.insert(key) }
        })
    }
}

/// A machine's heading inside a realm; click to fold its sessions away.
struct HostHeader: View {
    let group: Store.HostGroup
    let collapsed: Bool
    let toggle: () -> Void
    @EnvironmentObject var store: Store

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                    .frame(width: 10)
                Image(systemName: "desktopcomputer")
                Text(group.local ? "\(group.host)（這台）" : "\(group.host)（其他機器，只能看）").lineLimit(1)
                Text("\(group.count)").foregroundStyle(.tertiary)
                if !group.local, let at = store.staleHosts[group.host] {
                    Text("· 連線中斷，資料是\(relativeTime(at))的").foregroundStyle(.orange).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sbFont(.caption1)
        .foregroundStyle(.secondary)
        .padding(.top, 2)
        .selectionDisabled()
        .accessibilityLabel("\(group.host)，\(group.count) 個 session")
        .accessibilityValue(collapsed ? "已收合" : "已展開")
        .accessibilityHint("按一下\(collapsed ? "展開" : "收合")")
    }
}

struct ChatRow: View {
    @ObservedObject var chat: ChatSession
    var showRealm = false
    @EnvironmentObject var store: Store

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            StatusGlyph(status: chat.unread && chat.phase == .idle ? "unread" : chat.phase.key).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(chat.title).lineLimit(1)
                    Spacer(minLength: 2)
                    if showRealm { RealmBadge(realm: chat.realm, label: store.state?.realmLabel(chat.realm) ?? chat.realm, compact: true) }
                }
                Text(chat.phase == .needsPermission ? "要你處理：\(chat.permission?.summary ?? "")"
                     : "總機 · \((chat.cwd as NSString).lastPathComponent) · \(chat.unread && chat.phase == .idle ? "有新回覆" : chat.phase.text)")
                    .sbFont(.caption1).foregroundStyle(chat.phase == .needsPermission ? .orange : .secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

struct SessionRowView: View {
    let session: Session
    var showRealm = false
    @EnvironmentObject var store: Store
    @ObservedObject private var outbox = TerminalOutbox.shared

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            StatusGlyph(status: session.status).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(session.title).lineLimit(1)
                    Spacer(minLength: 2)
                    if showRealm { RealmBadge(realm: session.realm, label: store.state?.realmLabel(session.realm) ?? session.realm, compact: true) }
                }
                Text(subtitle).sbFont(.caption1).foregroundStyle(session.isWaiting ? .orange : .secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        if outbox.queued[session.outboxKey] != nil { return "有一則排隊中，它停下來就送 · \(session.statusText)" }
        if outbox.unsent[session.outboxKey] != nil { return "有一則沒送出 · \(session.statusText)" }
        if session.isWaiting { return session.statusText }
        let place = session.isBackground ? "背景" : "終端機"
        return "\(session.profile) · \(place) · \(session.folderName) · \(relativeTime(ms: session.statusSince))"
    }
}

// MARK: detail

struct DetailPane: View {
    @Binding var showDispatch: Bool
    @EnvironmentObject var store: Store

    var body: some View {
        let sel = store.selection ?? ""
        if sel.hasPrefix("chat:"), let c = store.chat(id: String(sel.dropFirst(5))) {
            ConversationView(chat: c).id(c.id)
        } else if sel.hasPrefix("conv:") {
            let conv = String(sel.dropFirst(5))
            if let c = store.chat(conversation: conv), c.isAlive {
                ConversationView(chat: c).id(c.id)
            } else if let s = store.session(conversation: conv) {
                ExternalSessionView(session: s).id(conv)
            } else {
                Placeholder(showDispatch: $showDispatch, note: "這個 session 已經結束了。")
            }
        } else if sel.hasPrefix("remote:"), let s = store.remoteSession(id: String(sel.dropFirst(7))) {
            RemoteSessionView(session: s).id(s.remoteId)
        } else if sel.hasPrefix("parked:"), let p = store.parked.first(where: { $0.id == String(sel.dropFirst(7)) }) {
            ParkedView(parked: p).id(p.id)
        } else {
            Placeholder(showDispatch: $showDispatch)
        }
    }
}

struct Placeholder: View {
    @Binding var showDispatch: Bool
    var note: String?
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.2.wave.2").font(.system(size: 44)).foregroundStyle(.tertiary)
            Text(note ?? "選左邊一個 session 來看它在做什麼、跟它對話").sbFont(.title3).foregroundStyle(.secondary)
            if store.waitingCount > 0 {
                Text("有 \(store.waitingCount) 個在等你，在左邊最上面。").foregroundStyle(.orange)
            }
            Button { showDispatch = true } label: { Label("派新工作", systemImage: "plus") }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            Text("⌘N 派新工作 · ⌘R 重新整理").sbFont(.caption1).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Per session, kept while the app runs: the unsent text in its box, messages
/// queued until it's idle, messages that couldn't be sent, sends in flight (so
/// nothing goes twice) and the last result. Queued messages go out from
/// `flush`, on every snapshot, whichever session is on screen -- but only to
/// the same process they were queued for. Text reaches a session through
/// `router`: its Terminal tab here, or `wd type` on another machine. The box
/// itself is only changed by you (never behind an input method's back).
@MainActor final class TerminalOutbox: ObservableObject {
    enum Route { case local(ProfileInfo), remote(HubRoute) }
    struct Note { let text: String; let ok: Bool }
    struct Queued: Codable { var text: String; let pid: Int; let host: String; let profile: String }
    static let shared = TerminalOutbox()
    var router: (Session) -> Route? = { _ in nil }
    // kept across restarts (a queued message waits for its process, which outlives the app)
    @Published var drafts: [String: String] = [:] { didSet { save() } }
    @Published private(set) var queued: [String: Queued] = [:] { didSet { save() } }
    @Published private(set) var unsent: [String: String] = [:] { didSet { save() } }

    private struct Saved: Codable { var drafts: [String: String]; var queued: [String: Queued]; var unsent: [String: String] }
    private static let savedKey = "terminalOutbox"
    private var loading = false

    init() {
        guard !Launch.demo, let data = UserDefaults.standard.data(forKey: Self.savedKey),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        loading = true
        drafts = saved.drafts
        queued = saved.queued
        unsent = saved.unsent
        loading = false
    }

    private func save() {
        guard !loading, !Launch.demo,
              let data = try? JSONEncoder().encode(Saved(drafts: drafts, queued: queued, unsent: unsent)) else { return }
        UserDefaults.standard.set(data, forKey: Self.savedKey)
    }
    @Published private(set) var sending: Set<String> = []
    @Published var notes: [String: Note] = [:]
    /// per session, bumped on every send (the transcript jumps to the bottom)
    @Published private(set) var sentCount: [String: Int] = [:]
    /// per session, bumped on everything you submit (the app's own message steps back)
    private var submissions: [String: Int] = [:]

    /// Sends now when the session is idle, otherwise queues it for this process.
    func submit(_ text: String, to s: Session) {
        let key = s.outboxKey
        submissions[key, default: 0] += 1
        drafts[key] = nil
        notes[key] = nil
        sentCount[key, default: 0] += 1
        if s.acceptsInput && queued[key] == nil && !sending.contains(key) {
            deliver(text, to: s)
        } else if var q = queued[key], q.pid == s.pid {
            q.text += "\n" + text
            queued[key] = q
        } else {
            queued[key] = Queued(text: text, pid: s.pid, host: s.host, profile: s.profile)
        }
    }

    /// How many messages you've submitted to this session (from this app).
    func revision(_ key: String) -> Int { submissions[key, default: 0] }

    /// The app's own message (醒來接續): typed now or not at all, into this
    /// machine's Terminal tab. Only when the session takes input, nothing of
    /// yours is queued for it or on its way, and you've submitted nothing since
    /// `revision` (yours carries the conversation on: a cancellation then);
    /// your draft and queue are left alone. `precheck` runs once the tab is
    /// found, `proceed` right before typing.
    func sendNow(_ text: String, to s: Session, note: String, revision: Int,
                 precheck: @escaping @MainActor (_ tty: String) async -> Error?,
                 proceed: @escaping @MainActor () -> Bool) async -> Result<Void, Error> {
        let key = s.outboxKey
        guard submissions[key, default: 0] == revision else { return .failure(CancellationError()) }
        guard s.acceptsInput, queued[key] == nil, !sending.contains(key) else {
            return .failure(Runner.TerminalSendError("它現在不在等輸入。", retryLater: true))
        }
        guard case .local(let p)? = router(s) else { return .failure(Runner.TerminalSendError("沒辦法送到這個 session。")) }
        sending.insert(key)
        let r = await Runner.sendToTerminal(sessionId: s.sessionId, pid: s.pid, profile: p, text: text, unattended: true,
                                            precheck: precheck,
                                            proceed: { [weak self] in
                                                guard let self else { return false }
                                                return self.submissions[key, default: 0] == revision && self.queued[key] == nil && proceed()
                                            })
        sending.remove(key)
        if case .success = r {
            notes[key] = Note(text: note, ok: true)
            sentCount[key, default: 0] += 1
        }
        return r
    }

    /// Takes a queued message back (into the unsent banner, from where it can go back into the box).
    func cancel(_ key: String) {
        guard let q = queued.removeValue(forKey: key) else { return }
        keepUnsent(key, q.text)
    }

    /// "放回輸入框": a click, so it can't collide with text being composed.
    func restoreUnsent(_ key: String) {
        guard let u = unsent.removeValue(forKey: key) else { return }
        drafts[key] = (drafts[key] ?? "").isEmpty ? u : u + "\n" + (drafts[key] ?? "")
    }

    func dropUnsent(_ key: String) { unsent[key] = nil }

    /// For a conversation continued elsewhere (an in-app chat): its unsent text and draft.
    func take(_ key: String) -> String? {
        let parts = [unsent.removeValue(forKey: key), queued.removeValue(forKey: key)?.text, drafts.removeValue(forKey: key)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        notes[key] = nil
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Called with every snapshot (this machine's and the hubs'): sends what's
    /// queued for sessions that are idle now -- if it's still the same process.
    func flush(_ sessions: [Session]) {
        for (key, q) in queued where !sending.contains(key) {
            guard let s = sessions.first(where: { $0.outboxKey == key }) else {
                queued[key] = nil
                keepUnsent(key, q.text, why: "它已經結束，排隊的訊息沒有送出。")
                continue
            }
            guard s.pid == q.pid, s.host == q.host, s.profile == q.profile else {
                queued[key] = nil
                keepUnsent(key, q.text, why: "它重新開過（換了一個行程），排隊的訊息沒有送出。")
                continue
            }
            guard s.acceptsInput else { continue }
            queued[key] = nil
            deliver(q.text, to: s)
        }
    }

    private func deliver(_ text: String, to s: Session) {
        let key = s.outboxKey
        guard let route = router(s) else {
            keepUnsent(key, text, why: "沒辦法送到這個 session。")
            return
        }
        sending.insert(key)
        Task {
            let r: Result<Void, Error>
            var local = false
            switch route {
            case .local(let p):
                local = true
                r = await Runner.sendToTerminal(sessionId: s.sessionId, pid: s.pid, profile: p, text: text)
            case .remote(let hub):
                r = await Runner.sendRemote(targets: hub.targets, wdCommand: hub.cmd, pid: s.pid, sessionId: s.sessionId, text: text)
            }
            sending.remove(key)
            switch r {
            case .success:
                notes[key] = Note(text: local ? "已送到終端機" : "已送到 \(s.host)", ok: true)
            case .failure(let e as Runner.TerminalSendError) where e.retryLater:
                // back to the front of the queue, still for this process
                let rest = queued[key]?.text
                queued[key] = Queued(text: rest.map { text + "\n" + $0 } ?? text, pid: s.pid, host: s.host, profile: s.profile)
            case .failure(let e):
                keepUnsent(key, text, why: e.localizedDescription)
            }
        }
    }

    private func keepUnsent(_ key: String, _ text: String, why: String? = nil) {
        unsent[key] = unsent[key].map { $0 + "\n" + text } ?? text
        if let why { notes[key] = Note(text: why, ok: false) }
    }
}

/// A message that couldn't go out: put it back into the box, or throw it away.
struct UnsentBanner: View {
    let text: String
    let restore: (() -> Void)?
    let drop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.bubble").foregroundStyle(.red)
            Text("沒送出：").foregroundStyle(.secondary)
            Text(text.replacingOccurrences(of: "\n", with: " ")).lineLimit(1).truncationMode(.tail).textSelection(.enabled)
            Spacer(minLength: 4)
            if let restore { Button("放回輸入框", action: restore).controlSize(.small) }
            Button("丟掉", action: drop).controlSize(.small)
        }
        .sbFont(.caption1)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.08)))
        .accessibilityElement(children: .combine)
    }
}

/// The message box under a session that isn't an in-app chat: Return sends,
/// or queues while it works; queued text and the last result show above.
struct SessionComposer: View {
    let session: Session
    @EnvironmentObject var store: Store
    @ObservedObject private var outbox = TerminalOutbox.shared

    private var key: String { session.outboxKey }
    private var draft: Binding<String> {
        Binding(get: { outbox.drafts[key] ?? "" }, set: { outbox.drafts[key] = $0.isEmpty ? nil : $0 })
    }
    private var canSend: Bool {
        !store.demo && store.route(for: session) != nil && !(outbox.drafts[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var target: String { session.host.isEmpty || session.host == store.state?.host ? "它的終端機分頁" : "\(session.host) 上它的 tmux 窗格" }
    private var hint: String {
        if session.acceptsInput { return "打字送進\(target)…（↩ 送出，⇧↩ 換行）" }
        return session.isWaiting ? "它在等你批准；現在送出會排隊，處理完、它停下來就送"
            : "它正在工作；現在送出會排隊，它停下來就送"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let q = outbox.queued[key] {
                QueuedBanner(text: q.text, note: "它停下來就送") { outbox.cancel(key) }
            }
            if let u = outbox.unsent[key] {
                UnsentBanner(text: u, restore: { outbox.restoreUnsent(key) }, drop: { outbox.dropUnsent(key) })
            }
            HStack(alignment: .bottom, spacing: 8) {
                PromptEditor(text: draft, placeholder: hint, minHeight: 40, tint: realmColor(session.realm), onSubmit: send)
                    .frame(height: 70)
                Button { send() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(canSend ? realmColor(session.realm) : Color.secondary.opacity(0.4))
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSend)
                    .help(session.acceptsInput ? "送到\(target)（↩ 或 ⌘↩）"
                          : "排隊：它停下來才打進去（工作中按下的 Enter 可能會落在權限選單上）")
                    .accessibilityLabel(session.acceptsInput ? "送出" : "排隊，等它停下來再送")
            }
            if let n = outbox.notes[key] {
                Label(n.text, systemImage: n.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .sbFont(.caption1).foregroundStyle(n.ok ? .green : .red).textSelection(.enabled)
            }
        }
    }

    private func send() {
        guard canSend, let text = outbox.drafts[key] else { return }
        outbox.submit(text, to: session)
    }
}

/// A session started outside the app (a terminal tab or `claude --bg`): its
/// transcript, with ways to talk to it.
struct ExternalSessionView: View {
    let session: Session
    @EnvironmentObject var store: Store
    @State private var items: [ChatItem] = []
    @State private var tail: TranscriptTail?
    @State private var busy = false
    @State private var note: String?
    @ObservedObject private var outbox = TerminalOutbox.shared

    var body: some View {
        VStack(spacing: 0) {
            ConversationHeader(title: session.title, realm: session.realm, profile: session.profile, cwd: session.cwd,
                               status: session.status, statusText: session.statusText) { EmptyView() }
            Divider()
            MessageList(items: items, working: session.isWorking, memoryKey: session.conversation,
                        followToken: outbox.sentCount[session.outboxKey] ?? 0)
            actionBar
        }
        .task(id: store.lastUpdate) { await reload() }
    }

    /// Terminal sessions: what you type here goes into its Terminal tab.
    private var canType: Bool { !session.isBackground && session.pid > 0 }

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(explanation).sbFont(.callout).foregroundStyle(.secondary)
            if canType { SessionComposer(session: session) }
            HStack(spacing: 8) {
                if session.isBackground {
                    Button { act { await take(fork: false) } } label: { Label("在總機接手", systemImage: "bubble.left.and.text.bubble.right") }
                        .buttonStyle(.borderedProminent).tint(realmColor(session.realm))
                        .disabled(session.status == "busy")
                        .help(session.status == "busy" ? "它正在工作，等它停下來再接手" : "停下背景執行，改在這裡接著對話")
                    if let p = store.profile(session.profile) {
                        Button { act { result(await Runner.attachInTerminal(Target(session), profile: p)) } } label: { Label("在終端機打開", systemImage: "terminal") }
                    }
                } else {
                    Button { act { result(await Runner.focusTerminal(pid: session.pid)) } } label: { Label("切到終端機", systemImage: "terminal") }
                        .buttonStyle(.borderedProminent).tint(realmColor(session.realm))
                    Button { act { await take(fork: true) } } label: { Label("在總機分出一份接著聊", systemImage: "arrow.triangle.branch") }
                        .help("複製到目前為止的對話，在總機繼續；終端機那邊不受影響")
                }
                if !session.bridgeSessionId.isEmpty, let st = store.state {
                    Button { note = Runner.openRemoteControl(bridge: session.bridgeSessionId, realm: session.realm, state: st) } label: {
                        Label("網頁接手", systemImage: "globe")
                    }
                }
                Spacer()
                if busy || outbox.sending.contains(session.outboxKey) { ProgressView().controlSize(.small) }
            }
            .disabled(busy || store.demo)
            if let note { Text(note).sbFont(.caption1).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(12)
        .background(.bar)
    }

    private var explanation: String {
        if session.isBackground {
            return session.isWaiting ? "它在背景等你回覆。用「在終端機打開」回覆權限，或接手到總機（那個待批准的動作會取消）。"
                : "這是背景執行的 session。接手後就能在這裡直接對話。"
        }
        return session.isWaiting ? "它在終端機裡等你批准或回答問題。請切過去處理（或用網頁接手）；這時送出的訊息會先排隊，免得誤選選項。"
            : "這個 session 開在終端機裡。在下面打字送出，會打進那個 Terminal 分頁，跟你在那裡打字一樣；它正在工作時會先排隊，停下來才送。要批准權限請切到終端機。"
    }

    /// Reads only what was appended since last time, off the main thread.
    private func reload() async {
        if store.demo { items = Demo.transcript(for: session); return }
        // look again when wd reports another path, or the file went away
        if let t = tail, (!session.transcript.isEmpty && session.transcript != t.url.path)
            || !FileManager.default.fileExists(atPath: t.url.path) {
            tail = nil
        }
        if tail == nil {
            guard let url = await Transcript.locate(reported: session.transcript, configDir: store.profile(session.profile)?.configDir,
                                                    sessionId: session.sessionId) else { return }
            tail = TranscriptTail(url: url)
        }
        if let new = await tail?.refresh() { items = new }
    }

    private func take(fork: Bool) async {
        if case .failure(let e) = await store.takeOver(Target(session), fork: fork) { note = e.localizedDescription }
    }

    private func result(_ r: Result<String, Error>) {
        if case .failure(let e) = r { note = e.localizedDescription }
    }

    private func act(_ op: @escaping () async -> Void) {
        busy = true
        note = nil
        Task { await op(); busy = false }
    }
}

struct ParkedView: View {
    let parked: ParkedSession
    @EnvironmentObject var store: Store
    @ObservedObject private var outbox = TerminalOutbox.shared
    /// its outbox entry: a conversation that ended on this machine
    private var parkedKey: String { "\(store.state?.host ?? "")|\(parked.id)" }
    @State private var items: [ChatItem] = []
    @State private var note: String?

    var body: some View {
        VStack(spacing: 0) {
            ConversationHeader(title: parked.title, realm: parked.realm, profile: parked.profile, cwd: parked.cwd,
                               status: "stopped", statusText: "已停止 \(parked.stoppedAt.map(relativeTime) ?? "")") { EmptyView() }
            Divider()
            MessageList(items: items, memoryKey: parked.id)
            HStack {
                Text("這個 session 已經結束，對話還在。").sbFont(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("從清單移除") { store.forget(parked) }
                Button { Task { if case .failure(let e) = await store.takeOver(Target(parked), fork: false) { note = e.localizedDescription } } } label: {
                    Label("在總機接著做", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent).tint(realmColor(parked.realm))
                .disabled(store.demo || store.takingOver.contains(parked.id))
            }
            .padding(12)
            .background(.bar)
            if let u = outbox.unsent[parkedKey] {
                UnsentBanner(text: u, restore: nil, drop: { outbox.dropUnsent(parkedKey) })
                    .padding(.horizontal, 12).padding(.bottom, 8)
                    .help("按「在總機接著做」時，這段字會放進新對話的輸入框")
            }
            if let note { Text(note).sbFont(.caption1).foregroundStyle(.red).padding(.bottom, 8) }
        }
        .task {
            guard let url = await Transcript.locate(reported: "", configDir: store.profile(parked.profile)?.configDir,
                                                    sessionId: parked.sessionId) else { return }
            items = await TranscriptTail(url: url).refresh() ?? []
        }
    }
}
