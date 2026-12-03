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

/// Per terminal session, kept while the app runs: unsent text, and which
/// sessions have a send in flight (so leaving and coming back can't send twice).
@MainActor final class TerminalOutbox: ObservableObject {
    static let shared = TerminalOutbox()
    var drafts: [String: String] = [:]
    @Published private(set) var sending: Set<String> = []

    func send(_ key: String, text: String, op: @escaping () async -> Result<Void, Error>) async -> Result<Void, Error> {
        guard !sending.contains(key) else { return .failure(SBError("上一則還在送。")) }
        sending.insert(key)
        defer { sending.remove(key) }
        let r = await op()
        if case .success = r, drafts[key] == text { drafts[key] = nil }
        return r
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
    @State private var sent: String?
    @State private var draft = ""
    @FocusState private var draftFocused: Bool
    @ObservedObject private var outbox = TerminalOutbox.shared

    var body: some View {
        VStack(spacing: 0) {
            ConversationHeader(title: session.title, realm: session.realm, profile: session.profile, cwd: session.cwd,
                               status: session.status, statusText: session.statusText) { EmptyView() }
            Divider()
            MessageList(items: items, working: session.status == "busy", memoryKey: session.conversation)
            actionBar
        }
        .task(id: store.lastUpdate) { await reload() }
        .onAppear { draft = outbox.drafts[session.conversation] ?? "" }
        .onChange(of: draft) { outbox.drafts[session.conversation] = draft.isEmpty ? nil : draft }
    }

    /// Terminal sessions: what you type here goes into its Terminal tab.
    private var canType: Bool { !session.isBackground && session.pid > 0 }
    private var sendingHere: Bool { outbox.sending.contains(session.conversation) }
    /// only while it's idle: a Return typed while it works could land on a permission prompt
    private var idle: Bool { session.status == "idle" }
    private var canSend: Bool {
        canType && idle && !sendingHere && !busy && !store.demo && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var composerHint: String {
        if session.isWaiting { return "它在等你批准，請先切到終端機處理" }
        if !idle { return "它正在工作，停下來後才能從這裡送（要插話請切到終端機）" }
        return "打字送進它的終端機分頁…（⌘↩ 送出）"
    }

    @ViewBuilder private var terminalComposer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            PromptEditor(text: $draft, placeholder: composerHint,
                         minHeight: 40, focused: $draftFocused, tint: realmColor(session.realm))
                .frame(height: 70)
                .disabled(session.isWaiting || sendingHere)
            Button { sendToTerminal() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)) }
                .buttonStyle(.plain)
                .foregroundStyle(canSend ? realmColor(session.realm) : Color.secondary.opacity(0.4))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
                .help(idle ? "送到它的終端機分頁（⌘↩）" : "只有它閒置時能送：這時按下的 Enter 可能會選到權限選單的選項")
                .accessibilityLabel("送到終端機")
        }
    }

    private func sendToTerminal() {
        guard canSend, let p = store.profile(session.profile) else { return }
        let text = draft, key = session.conversation, sid = session.sessionId, pid = session.pid
        outbox.drafts[key] = text
        note = nil
        sent = nil
        Task {
            let r = await outbox.send(key, text: text) { await Runner.sendToTerminal(sessionId: sid, pid: pid, profile: p, text: text) }
            switch r {
            case .success:
                if draft == text { draft = "" }
                sent = "已送到終端機"
                store.refresh()
            case .failure(let e):
                note = e.localizedDescription
            }
        }
    }

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(explanation).sbFont(.callout).foregroundStyle(.secondary)
            if canType { terminalComposer }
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
                if let sent, note == nil { Label(sent, systemImage: "checkmark.circle.fill").sbFont(.caption1).foregroundStyle(.green) }
                if busy || sendingHere { ProgressView().controlSize(.small) }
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
        return session.isWaiting ? "它在終端機裡等你批准或回答問題。請切過去處理（或用網頁接手）；這時不能從這裡送字，免得誤選選項。"
            : "這個 session 開在終端機裡。它閒置時，在下面打字會直接送進那個 Terminal 分頁，跟你在那裡打字一樣；要批准權限或插話時請切到終端機。"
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
            if let note { Text(note).sbFont(.caption1).foregroundStyle(.red).padding(.bottom, 8) }
        }
        .task {
            guard let url = await Transcript.locate(reported: "", configDir: store.profile(parked.profile)?.configDir,
                                                    sessionId: parked.sessionId) else { return }
            items = await TranscriptTail(url: url).refresh() ?? []
        }
    }
}
