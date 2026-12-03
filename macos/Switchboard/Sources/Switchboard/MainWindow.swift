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
                    .keyboardShortcut("j")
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
            }
            if let e = store.error {
                Label(e, systemImage: "exclamationmark.triangle.fill").sbFont(.caption1).foregroundStyle(.red)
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
                let liveConvs = Set(store.externalSessions.map(\.conversation))
                let chats = store.chats.filter { $0.realm == realm && $0.phase != .needsPermission
                    && ($0.isAlive || !liveConvs.contains($0.conversation ?? "")) }
                let sessions = store.externalSessions.filter { $0.realm == realm && !$0.isWaiting }
                    .sorted { ($0.sortRank, -$0.statusSince) < ($1.sortRank, -$1.statusSince) }
                Section {
                    ForEach(chats) { c in ChatRow(chat: c).tag("chat:\(c.id)") }
                    ForEach(sessions) { s in SessionRowView(session: s).tag("conv:\(s.conversation)") }
                    let others = store.remote.filter { $0.realm == realm && !($0.isWaiting && !$0.isStale) }
                    ForEach(Array(Set(others.map(\.host))).sorted(), id: \.self) { host in
                        HStack(spacing: 4) {
                            Label("\(host)（其他機器，只能看）", systemImage: "desktopcomputer")
                            if let at = store.staleHosts[host] {
                                Text("· 連線中斷，資料是\(relativeTime(at))的").foregroundStyle(.orange)
                            }
                        }
                        .sbFont(.caption2).foregroundStyle(.secondary).padding(.top, 4)
                        ForEach(others.filter { $0.host == host }) { s in RemoteRow(session: s).tag("remote:\(s.remoteId)") }
                    }
                    if chats.isEmpty && sessions.isEmpty && others.isEmpty {
                        Text("沒有 session").sbFont(.caption1).foregroundStyle(.tertiary)
                    }
                } header: {
                    HStack(spacing: 6) {
                        RealmBadge(realm: realm, label: store.state?.realmLabel(realm) ?? realm, compact: true)
                        Text("\(chats.count + sessions.count + store.remote.filter { $0.realm == realm && !($0.isWaiting && !$0.isStale) }.count)").foregroundStyle(.secondary)
                    }
                }
            }
            if !store.parked.isEmpty {
                Section("最近結束") {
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

/// A session started outside the app (a terminal tab or `claude --bg`): its
/// transcript, read-only, with ways to talk to it.
struct ExternalSessionView: View {
    let session: Session
    @EnvironmentObject var store: Store
    @State private var items: [ChatItem] = []
    @State private var loadedSize: UInt64 = 0
    @State private var busy = false
    @State private var note: String?

    var body: some View {
        VStack(spacing: 0) {
            ConversationHeader(title: session.title, realm: session.realm, profile: session.profile, cwd: session.cwd,
                               status: session.status, statusText: session.statusText) { EmptyView() }
            Divider()
            MessageList(items: items, working: session.status == "busy")
            actionBar
        }
        .task(id: store.lastUpdate) { reload() }
    }

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(explanation).sbFont(.callout).foregroundStyle(.secondary)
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
                if busy { ProgressView().controlSize(.small) }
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
        return session.isWaiting ? "它在終端機裡等你回覆。切過去回覆，或用網頁接手。"
            : "這個 session 開在終端機裡。要在這裡對話：在那邊打 /exit，它會移到左邊的「最近結束」，再按「在總機接著做」；或者分出一份在這裡接著聊。"
    }

    private func reload() {
        // the reported path, while it still exists; otherwise look it up again
        let known = session.transcript.isEmpty || !FileManager.default.fileExists(atPath: session.transcript)
            ? nil : URL(fileURLWithPath: session.transcript)
        guard let url = known ?? store.profile(session.profile).flatMap({ Transcript.file(configDir: $0.configDir, sessionId: session.sessionId) })
        else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        guard size != loadedSize else { return }
        loadedSize = size
        items = Transcript.load(url, maxBytes: 600_000)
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
            MessageList(items: items)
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
            if let p = store.profile(parked.profile), let url = Transcript.file(configDir: p.configDir, sessionId: parked.sessionId) {
                items = Transcript.load(url, maxBytes: 600_000)
            }
        }
    }
}
