import SwiftUI

/// Sessions on other machines, read from each realm's hub (the board's own
/// /api/state on its local view port). Read-only: like the web board, you see
/// what each one is doing, but you can't talk to it from here.
struct HubState: Decodable {
    struct Info: Decodable { var host: String? }
    var sessions: [Session]
    /// the hub's own machine
    var hub: Info?
}

enum Hubs {
    static func fetch(port: Int) async -> Result<HubState, Error> {
        guard let url = URL(string: "http://localhost:\(port)/api/state") else { return .failure(SBError("bad port")) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return .failure(SBError("看板回應異常")) }
            let dec = JSONDecoder()
            dec.keyDecodingStrategy = .convertFromSnakeCase
            return .success(try dec.decode(HubState.self, from: data))
        } catch {
            return .failure(error)
        }
    }
}

struct RemoteRow: View {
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
                Text(session.isStale ? "\(session.host) · 很久沒回報，可能已離線"
                     : session.isWaiting ? "\(session.host) · \(session.statusText)"
                     : "\(session.host) · \(session.profile) · \(relativeTime(ms: session.statusSince))")
                    .sbFont(.caption1).foregroundStyle(session.isWaiting && !session.isStale ? .orange : .secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

struct RemoteSessionView: View {
    let session: Session
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(spacing: 0) {
            ConversationHeader(title: session.title, realm: session.realm, profile: "\(session.host) · \(session.profile)",
                               cwd: session.cwd, status: session.isStale ? "unknown" : session.status,
                               statusText: session.isStale ? "很久沒回報，狀態可能是舊的" : session.statusText) { EmptyView() }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !session.awaySummary.isEmpty { block("它在做什麼", session.awaySummary) }
                    if !session.lastPrompt.isEmpty { block("最後一句指令", session.lastPrompt) }
                    if !session.lastReply.isEmpty { block("它最後的回覆", session.lastReply) }
                    if session.awaySummary.isEmpty && session.lastPrompt.isEmpty && session.lastReply.isEmpty {
                        Text("這台機器只回報狀態，沒有傳內容過來。").foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(explanation, systemImage: canType ? "keyboard" : "eye")
                        .sbFont(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("在看板打開") { store.boardRealm = session.realm; openWindow(id: "board") }
                }
                if canType { SessionComposer(session: session) }
            }
            .padding(12)
            .background(.bar)
        }
    }

    private var canType: Bool { store.route(for: session) != nil && !store.demo }

    private var explanation: String {
        if canType {
            return "這個 session 在 \(session.host) 的 tmux 裡。在下面打字送出，會打進它的 tmux 窗格；它在忙時先排隊，停下來才送。批准權限請到那台機器或用網頁接手。"
        }
        if session.tmux.isEmpty { return "這個 session 在 \(session.host) 上，但不在 tmux 裡，總機只能看。" }
        return "總機不知道怎麼連到 \(session.host)（它不是這邊 hub 所在的機器），只能看。"
    }

    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).sbFont(.caption1, weight: .bold).foregroundStyle(.secondary)
            // links dropped: hub-supplied content must not open local app handlers
            MarkdownText(text: text, links: false)
        }
    }
}
