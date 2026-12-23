import AppKit
import SwiftUI

/// The menu-bar popover: a glance (who needs you, what's running) and the way
/// into the main window. Conversations happen in the main window.
struct MenuView: View {
    @EnvironmentObject var store: Store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 360)
        .sbScaled(store.fontScale)
        .onAppear { store.refresh() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.2.wave.2.fill").sbFont(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("總機").sbFont(.headline, weight: .semibold)
                Text(summary).sbFont(.caption1).foregroundStyle(store.waitingCount > 0 ? .orange : .secondary)
            }
            Spacer()
            Button { store.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help("重新整理").accessibilityLabel("重新整理")
            SettingsMenu()
        }
        .padding(12)
    }

    @ViewBuilder private var content: some View {
        if let e = store.error, store.state == nil {
            VStack(alignment: .leading, spacing: 6) {
                Label("還連不上 wd", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).sbFont(.headline, weight: .semibold)
                Text(e).sbFont(.caption1).foregroundStyle(.secondary).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        } else if store.state == nil {
            ProgressView("讀取中…").padding(24)
        } else if store.externalSessions.isEmpty && store.chats.isEmpty && store.remoteShown.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "moon.zzz").sbFont(.title1).foregroundStyle(.tertiary)
                Text("這台電腦現在沒有 Claude Code session").sbFont(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(24)
        } else {
            FittingScroll(maxHeight: 420) {
                VStack(alignment: .leading, spacing: 12) {
                    if store.waitingCount > 0 { needsYou }
                    ForEach(store.state?.realms ?? [], id: \.self) { realm in realmBlock(realm) }
                }
                .padding(12)
            }
        }
    }

    private var needsYou: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("需要你", systemImage: "exclamationmark.circle.fill").sbFont(.caption1, weight: .bold).foregroundStyle(.orange)
            ForEach(store.chatsNeedingYou) { c in
                GlanceRow(title: c.title, detail: "要你處理：\(c.permission?.summary ?? "")", status: c.phase.key, realm: c.realm) {
                    open("chat:\(c.id)")
                }
            }
            ForEach(store.waiting) { s in
                GlanceRow(title: s.title, detail: s.statusText, status: s.status, realm: s.realm) { open("conv:\(s.conversation)") }
            }
            ForEach(store.remoteWaiting) { s in
                GlanceRow(title: s.title, detail: "\(s.host) · \(s.statusText)", status: s.status, realm: s.realm) { open("remote:\(s.remoteId)") }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.10)))
    }

    private func realmBlock(_ realm: String) -> some View {
        let chats = store.chats.filter { $0.realm == realm && $0.phase != .needsPermission }
        let sessions = store.externalSessions.filter { $0.realm == realm && !$0.isWaiting }
            .sorted { ($0.sortRank, -$0.statusSince) < ($1.sortRank, -$1.statusSince) }
        let busy = chats.filter { $0.phase == .working }.count + sessions.filter { $0.status == "busy" }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                RealmBadge(realm: realm, label: store.state?.realmLabel(realm) ?? realm)
                Text("\(chats.count + sessions.count) 個 · \(busy) 個工作中").sbFont(.caption1).foregroundStyle(.secondary)
            }
            ForEach(chats.prefix(4)) { c in
                GlanceRow(title: c.title, detail: "總機 · \(c.phase.text)", status: c.phase.key, realm: realm, showRealm: false) { open("chat:\(c.id)") }
            }
            ForEach(sessions.prefix(max(0, 6 - min(chats.count, 4)))) { s in
                GlanceRow(title: s.title, detail: "\(s.isBackground ? "背景" : "終端機") · \(s.statusText)", status: s.status, realm: realm, showRealm: false) {
                    open("conv:\(s.conversation)")
                }
            }
            let more = chats.count + sessions.count - min(chats.count, 4) - min(sessions.count, max(0, 6 - min(chats.count, 4)))
            if more > 0 {
                Button("還有 \(more) 個…") { open(nil) }.buttonStyle(.link).sbFont(.caption1)
            }
        }
        .padding(.leading, 10)
        .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 2).fill(realmColor(realm)).frame(width: 3) }
    }

    private var footer: some View {
        HStack {
            Button { open(nil) } label: { Label("打開總機", systemImage: "macwindow") }
                .keyboardShortcut("o")
            Spacer()
            Button { activateApp(); openWindow(id: "dispatch") } label: { Label("派新工作", systemImage: "plus") }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("n")
        }
        .padding(10)
    }

    private var summary: String {
        guard store.state != nil else { return "讀取中…" }
        let total = store.externalSessions.count + store.chats.count + store.remoteShown.count
        return store.waitingCount > 0 ? "\(store.waitingCount) 個在等你 · 共 \(total) 個" : "沒有在等你的 · 共 \(total) 個"
    }

    private func open(_ selection: String?) {
        if let selection { store.selection = selection }
        activateApp()
        openWindow(id: "main")
    }
}

struct GlanceRow: View {
    let title: String
    let detail: String
    let status: String
    let realm: String
    var showRealm = true
    let action: () -> Void
    @EnvironmentObject var store: Store
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                StatusGlyph(status: status)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1)
                    Text(detail).sbFont(.caption1).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if showRealm { RealmBadge(realm: realm, label: store.state?.realmLabel(realm) ?? realm, compact: true) }
                Image(systemName: "chevron.right").sbFont(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Color.primary.opacity(0.07) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel("\(title)，\(detail)")
        .accessibilityHint("在總機打開")
    }
}

struct SettingsMenu: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Menu {
            Toggle("有人等你時通知", isOn: $store.notifyOnWaiting)
            Toggle("電腦醒來後，自動接續斷在半路的 session", isOn: $store.resumeAfterWake)
            Toggle("登入時開啟總機", isOn: Binding(get: { store.launchAtLogin }, set: { store.launchAtLogin = $0 }))
            Toggle("打開總機時顯示主視窗", isOn: $store.openMainAtLaunch)
            Divider()
            Button("打開紀錄檔") { NSWorkspace.shared.open(Log.url) }
            Button("說明（README）") {
                NSWorkspace.shared.open(URL(string: "https://github.com/lzrong0203/working-dashboard/blob/main/macos/README.md")!)
            }
            Divider()
            Button("結束總機") { quit() }.keyboardShortcut("q")
        } label: {
            Image(systemName: "gearshape")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("設定")
    }

    private func quit() { NSApp.terminate(nil) }  // the app delegate asks first if chats are open
}
