import AppKit
import Foundation
import ServiceManagement
import UserNotifications

/// App state: the latest `wd sessions` snapshot, stopped background work that
/// can still be continued, and "now waiting for you" notifications.
@MainActor
final class Store: ObservableObject {
    @Published var state: LocalState?
    @Published var error: String?
    @Published var lastUpdate: Date?
    @Published private(set) var parked: [ParkedSession] = []
    /// conversations the app talks to directly (stream-json), newest first
    @Published private(set) var chats: [ChatSession] = []
    /// main-window selection: "chat:<id>", "conv:<profile|sessionId>" or "parked:<profile|sessionId>"
    @Published var selection: String?
    /// sessions on other machines, from the hubs (read-only)
    @Published private(set) var remote: [Session] = []
    @Published var fontScale: Double = UserDefaults.standard.object(forKey: "fontScale") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(fontScale, forKey: "fontScale") }
    }
    @Published var openMainAtLaunch: Bool = UserDefaults.standard.object(forKey: "openMainAtLaunch") as? Bool ?? true {
        didSet { UserDefaults.standard.set(openMainAtLaunch, forKey: "openMainAtLaunch") }
    }
    private var remoteTimer: Timer?
    /// last good snapshot per hub port: a tunnel that stalls for a moment must not
    /// make that machine's sessions vanish
    private var remoteCache: [Int: (sessions: [Session], at: Date)] = [:]
    private var remoteRefreshing = false
    private var remoteTick = 0
    /// host -> when its data was last refreshed, for hosts whose hub is currently unreachable
    @Published private(set) var staleHosts: [String: Date] = [:]
    /// realm -> the machine its hub runs on (from the hub itself)
    private var hubHosts: [String: String] = [:]

    func zoom(_ step: Double) { fontScale = step == 0 ? 1.0 : min(1.8, max(0.8, ((fontScale * 10).rounded() + step) / 10)) }

    @Published var notifyOnWaiting: Bool = UserDefaults.standard.object(forKey: "notifyOnWaiting") as? Bool ?? true {
        didSet { UserDefaults.standard.set(notifyOnWaiting, forKey: "notifyOnWaiting") }
    }
    /// 醒來接續 (see WakeResume)
    @Published var resumeAfterWake: Bool = UserDefaults.standard.object(forKey: WakeResume.enabledKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(resumeAfterWake, forKey: WakeResume.enabledKey); WakeResume.shared.setEnabled(resumeAfterWake) }
    }

    let demo = Launch.demo
    private let watcher = Watcher()
    private var lastStatus: [String: String]?
    /// sessions seen, by conversation key; stoppedAt is set once one disappears
    private var known: [String: ParkedSession] = [:]
    private static let knownKey = "knownBackgroundSessions"
    private static let keepSeconds: TimeInterval = 7 * 86400

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.knownKey),
           let list = try? JSONDecoder().decode([ParkedSession].self, from: data) {
            known = Dictionary(list.filter { !Self.isSelfTest($0.name) }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// Live sessions not already shown as an in-app chat, and not scratch ones.
    var externalSessions: [Session] { liveExternal.filter { !Self.isTemp($0.cwd) } }
    private var liveExternal: [Session] {
        // only chats with a live process own their conversation; an ended chat
        // must not hide the same conversation running elsewhere
        let owned = Set(chats.filter(\.isAlive).compactMap(\.conversation))
        return (state?.sessions ?? []).filter { !owned.contains($0.conversation) }
    }
    /// Scratch sessions: started in a temp folder (test runs, throwaway agents
    /// another session spawns). Listed apart, folded, never in 需要你, never notified.
    var scratchSessions: [Session] {
        liveExternal.filter { Self.isTemp($0.cwd) }.sorted { $0.statusSince > $1.statusSince }
    }
    var scratchRemote: [Session] { remote.filter { Self.isTemp($0.cwd) }.sorted { $0.statusSince > $1.statusSince } }
    /// other machines' sessions, minus scratch ones
    var remoteShown: [Session] { remote.filter { !Self.isTemp($0.cwd) } }
    var waiting: [Session] { externalSessions.filter(\.isWaiting).sorted { $0.statusSince < $1.statusSince } }
    var chatsNeedingYou: [ChatSession] { chats.filter { $0.phase == .needsPermission } }
    var remoteWaiting: [Session] { remoteShown.filter { $0.isWaiting && !$0.isStale } }
    /// the scratch section is open (folded by default)
    @Published var showScratch: Bool = UserDefaults.standard.bool(forKey: "showScratch") {
        didSet { UserDefaults.standard.set(showScratch, forKey: "showScratch") }
    }
    /// realms to show: local profiles' realms first, then any realm seen only on a hub
    var allRealms: [String] {
        var r = state?.realms ?? []
        for s in remote where !r.contains(s.realm) { r.append(s.realm) }
        return r
    }
    @Published var boardRealm: String?
    var waitingCount: Int { waiting.count + chatsNeedingYou.count + remoteWaiting.count }

    func chat(id: String) -> ChatSession? { chats.first { $0.id == id } }
    func chat(conversation: String) -> ChatSession? { chats.first { $0.conversation == conversation } }

    /// New in-app conversation: starts claude in stream-json mode and sends the first prompt.
    @discardableResult
    func startChat(profile: ProfileInfo, folder: String, prompt: String, name: String) -> ChatSession {
        let c = ChatSession(profile: profile, cwd: folder, title: name)
        adopt(c)
        if !demo {
            c.start(name: name)
            c.send(prompt)
        }
        return c
    }

    /// Continues a conversation in the app. Background work is stopped first and
    /// resumed here (same conversation); `fork` continues a copy instead, which
    /// leaves a session that is still open in a terminal untouched.
    @Published private(set) var takingOver: Set<String> = []

    func takeOver(_ t: Target, fork: Bool) async -> Result<ChatSession, Error> {
        let key = "\(t.profile)|\(t.sessionId)"
        guard !takingOver.contains(key) else { return .failure(SBError("正在接手中，請稍候。")) }
        takingOver.insert(key)
        defer { takingOver.remove(key) }
        guard let p = profile(t.profile) else { return .failure(SBError("找不到 \(t.profile) 這個帳號的設定。")) }
        if let want = t.configDir, want != p.configDir {
            return .failure(SBError("「\(t.profile)」現在指向另一個帳號設定，為了不用錯帳號，沒有接手。"))
        }
        if p.realm != t.realm {
            return .failure(SBError("「\(t.profile)」現在屬於另一邊（\(p.realm)），為了不用錯帳號，沒有接手。"))
        }
        // claude -p skips the trust prompt: check the folder against the account's trust now
        guard isTrusted(t.cwd, by: p) else {
            return .failure(SBError("「\(p.label)」帳號沒有信任 \(t.cwd)，所以沒有接手。"))
        }
        if !fork, let c = chat(conversation: key), c.isAlive {
            selection = "chat:\(c.id)"
            return .success(c)
        }
        if !fork {
            // recheck now, not the last snapshot: it may have been resumed in a terminal since
            if let live = session(conversation: "\(t.profile)|\(t.sessionId)"), !live.isBackground {
                return .failure(SBError("它現在開在終端機裡。要在總機繼續，請用「分出一份接著聊」，或先在那邊 /exit。"))
            }
            if case .failure(let e) = await Runner.ensureStopped(t, profile: p, force: false) { return .failure(e) }
        }
        let configDir = p.configDir, sid = t.sessionId
        let history = await Task.detached { Transcript.file(configDir: configDir, sessionId: sid).map { Transcript.load($0) } ?? [] }.value
        // reconnecting an ended in-app chat reuses its row, and keeps what was typed but not sent
        var carried: [String] = []
        if !fork, let old = chat(conversation: key) {
            carried += [old.queued, old.draft].compactMap { $0 }.filter { !$0.isEmpty }
            chats.removeAll { $0.id == old.id }
        }
        if !fork, let pending = TerminalOutbox.shared.take("\(state?.host ?? "")|\(key)") { carried.append(pending) }  // typed in its terminal view
        let c = ChatSession(profile: p, cwd: t.cwd, title: fork ? "\(t.title)（分支）" : t.title, history: history,
                            sessionId: fork ? nil : t.sessionId)
        c.draft = carried.joined(separator: "\n")
        adopt(c)
        c.start(resume: t.sessionId, fork: fork)
        Log.write("take-over profile=\(p.label) session=\(t.sessionId) fork=\(fork)")
        return .success(c)
    }

    func closeChat(_ c: ChatSession) {
        c.close()
        chats.removeAll { $0.id == c.id }
        if selection == "chat:\(c.id)" { selection = nil }
    }

    private func adopt(_ c: ChatSession) {
        c.onPhaseChange = { [weak self] c in self?.chatPhaseChanged(c) }
        // remember app-started conversations as soon as they have an id, so they
        // show up under 最近結束 even if no snapshot ever saw them
        c.onSessionId = { [weak self] c in self?.remember(c) }
        c.isSelected = { [weak self, weak c] in
            guard let self, let c else { return false }
            return NSApp.isActive && self.selection == "chat:\(c.id)"
        }
        chats.insert(c, at: 0)
        selection = "chat:\(c.id)"
    }

    private func chatPhaseChanged(_ c: ChatSession) {
        objectWillChange.send()
        if case .ended = c.phase { recomputeParked() }
        // no alert for the conversation you're looking at
        guard c.phase == .needsPermission, notifyOnWaiting, canNotify, !c.isSelected() else { return }
        let n = UNMutableNotificationContent()
        n.title = "\(c.title) 要你批准"
        n.body = [state?.realmLabel(c.realm) ?? c.realm, c.permission?.summary ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        n.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "perm-\(c.id)-\(Date().timeIntervalSince1970)", content: n, trigger: nil))
    }

    func start() {
        defer { if let tag = Launch.value("--select") { selection = tag } }
        if demo {
            state = Demo.state
            parked = Demo.parked
            lastUpdate = Date()
            if let p = state?.profiles.first { adopt(Demo.chat(p)) }
            remote = Demo.remote
            return
        }
        if canNotify {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        Log.write("start wd=\(Runner.toolchain.wd ?? "-") claude=\(Runner.toolchain.claude ?? "-")")
        TerminalOutbox.shared.router = { [weak self] s in self?.route(for: s) }
        watcher.onState = { [weak self] st in self?.apply(st) }
        watcher.onError = { [weak self] e in self?.error = e }
        watcher.start()
        WakeResume.shared.start(store: self)
        // every 15 s while a window is open, once a minute otherwise (each read
        // goes through the hub's ssh tunnel)
        remoteTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let visible = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
                self.remoteTick += 1
                if visible || self.remoteTick % 4 == 0 { await self.refreshRemote() }
            }
        }
    }

    func refresh() {
        if !demo {
            watcher.poke()
            Task { await refreshRemote() }
        }
    }

    /// Other machines' sessions from each realm's hub; this machine's own come from wd.
    func refreshRemote() async {
        guard let st = state, !remoteRefreshing else { return }
        remoteRefreshing = true
        defer { remoteRefreshing = false }
        var stale: [String: Date] = [:]
        let now = Date()
        for port in Set(st.views.values) {
            switch await Hubs.fetch(port: port) {
            case .success(let hub):
                let list = hub.sessions
                if let h = hub.hub?.host { for (realm, p) in st.views where p == port { hubHosts[realm] = h } }
                remoteCache[port] = (list.filter { $0.host != st.host && $0.status != "gone" }, now)
            case .failure:
                guard let c = remoteCache[port] else { continue }
                if now.timeIntervalSince(c.at) > 600 {
                    remoteCache[port] = nil  // unreachable for 10 minutes: stop showing old data
                } else {
                    for h in Set(c.sessions.map(\.host)) { stale[h] = c.at }
                }
            }
        }
        for port in remoteCache.keys where !st.views.values.contains(port) { remoteCache[port] = nil }
        staleHosts = stale
        remote = remoteCache.values.flatMap(\.sessions)
            .sorted { ($0.host, $0.sortRank, -$0.statusSince) < ($1.host, $1.sortRank, -$1.statusSince) }
        // the local snapshot may have moved on while the hubs answered: use the latest
        TerminalOutbox.shared.flush((state?.sessions ?? []) + remote)
    }

    /// How text typed for a session reaches it: this machine's Terminal tab, or
    /// `wd type` on its hub machine over ssh (tmux sessions only). nil = can't.
    func route(for s: Session) -> TerminalOutbox.Route? {
        guard let st = state else { return nil }
        if s.host.isEmpty || s.host == st.host {
            guard !s.isBackground, s.pid > 0, let p = st.profile(s.profile) else { return nil }
            return .local(p)
        }
        guard !s.tmux.isEmpty, s.pid > 0, let r = st.hubs[s.realm], !r.targets.isEmpty, hubHosts[s.realm] == s.host else { return nil }
        return .remote(r)
    }

    func remoteSession(id: String) -> Session? { remote.first { $0.remoteId == id } }

    private func apply(_ st: LocalState) {
        let first = state == nil
        if first || error != nil { Log.write("state ok: \(st.sessions.count) sessions") }
        defer { if first { Task { await refreshRemote() } } }
        notifyTransitions(st.sessions.filter { !Self.isTemp($0.cwd) })
        trackBackground(st.sessions)
        state = st
        TerminalOutbox.shared.flush(st.sessions + remote)
        error = nil
        lastUpdate = Date()
    }

    func session(conversation: String) -> Session? { state?.sessions.first { $0.conversation == conversation } }

    func target(conversation: String) -> Target? {
        if let s = session(conversation: conversation) { return Target(s) }
        if let p = parked.first(where: { $0.id == conversation }) { return Target(p) }
        return nil
    }

    func profile(_ label: String) -> ProfileInfo? { state?.profile(label) }

    /// ⌘J: select the next conversation that needs you (cycles).
    func selectNextNeedingYou() {
        let tags = chatsNeedingYou.map { "chat:\($0.id)" } + waiting.map { "conv:\($0.conversation)" }
            + remoteWaiting.map { "remote:\($0.remoteId)" }
        guard !tags.isEmpty else { return }
        if let cur = selection, let i = tags.firstIndex(of: cur) {
            selection = tags[(i + 1) % tags.count]
        } else {
            selection = tags[0]
        }
    }

    func forget(_ p: ParkedSession) {
        if demo { parked.removeAll { $0.id == p.id }; return }
        known[p.id] = nil
        saveKnown()
        recomputeParked()
    }

    // MARK: stopped background work

    /// Remembers sessions so that, once one ends (stopped in the background or
    /// /exit in a terminal), it can still be continued from the app. Sessions
    /// in temp folders (short-lived tool runs) are ignored.
    private func trackBackground(_ sessions: [Session]) {
        var changed = false
        let tracked = sessions.filter { !Self.isTemp($0.cwd) && !$0.sessionId.isEmpty && !Self.isSelfTest($0.name) }
        let live = Set(tracked.map(\.conversation)).union(chats.filter(\.isAlive).compactMap(\.conversation))
        for s in tracked {
            let entry = ParkedSession(profile: s.profile, realm: s.realm, sessionId: s.sessionId, name: s.title, cwd: s.cwd, stoppedAt: nil,
                                      configDir: state?.profile(s.profile)?.configDir ?? profile(s.profile)?.configDir)
            if known[s.conversation] != entry { known[s.conversation] = entry; changed = true }
        }
        let now = Date()
        for (k, p) in known {
            if !live.contains(k) && p.stoppedAt == nil {
                var q = p
                q.stoppedAt = now
                known[k] = q
                changed = true
            } else if let t = p.stoppedAt, now.timeIntervalSince(t) > Self.keepSeconds {
                known[k] = nil
                changed = true
            }
        }
        // keep at most 20 ended entries
        let ended = known.values.filter { $0.stoppedAt != nil }.sorted { ($0.stoppedAt ?? .distantPast) > ($1.stoppedAt ?? .distantPast) }
        for p in ended.dropFirst(20) { known[p.id] = nil; changed = true }
        if changed { saveKnown() }
        recomputeParked()
    }

    private static func isSelfTest(_ name: String) -> Bool { name.hasPrefix("switchboard-selftest") }

    static func isTemp(_ path: String) -> Bool {
        let tmp = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath
        return ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/", tmp].contains { path.hasPrefix($0) }
    }

    private func recomputeParked() {
        let alive = Set(chats.filter(\.isAlive).compactMap(\.conversation))
        parked = known.values.filter { $0.stoppedAt != nil && !alive.contains($0.id) }
            .sorted { ($0.stoppedAt ?? .distantPast) > ($1.stoppedAt ?? .distantPast) }
    }

    private func remember(_ c: ChatSession) {
        guard !demo, let sid = c.sessionId, let conv = c.conversation else { return }
        known[conv] = ParkedSession(profile: c.profile.label, realm: c.realm, sessionId: sid, name: c.title, cwd: c.cwd, stoppedAt: nil,
                                    configDir: c.profile.configDir)
        saveKnown()
    }

    private func saveKnown() {
        if let data = try? JSONEncoder().encode(Array(known.values)) {
            UserDefaults.standard.set(data, forKey: Self.knownKey)
        }
    }

    // MARK: notifications

    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil && !demo }

    private func notifyTransitions(_ sessions: [Session]) {
        let now = Dictionary(sessions.map { ($0.conversation, $0.status) }, uniquingKeysWith: { a, _ in a })
        defer { lastStatus = now }
        // the first snapshot only sets the baseline: no burst of alerts at launch
        guard let before = lastStatus, notifyOnWaiting, canNotify else { return }
        for s in sessions where s.isWaiting && before[s.conversation] != "waiting" {
            let c = UNMutableNotificationContent()
            c.title = "\(s.title) 在等你"
            c.body = [state?.realmLabel(s.realm) ?? s.realm, s.profile, s.statusDetail].filter { !$0.isEmpty }.joined(separator: " · ")
            c.sound = .default
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "waiting-\(s.conversation)-\(s.statusSince)", content: c, trigger: nil))
        }
    }

    // MARK: sidebar

    /// One machine's rows inside a realm: this machine (in-app chats and local
    /// sessions) or another machine (read-only, from the hub).
    struct HostGroup: Identifiable {
        let realm: String
        let host: String
        let local: Bool
        let chats: [ChatSession]
        let sessions: [Session]
        var id: String { "host:\(realm)/\(host)" }
        var count: Int { chats.count + sessions.count }
    }

    /// Collapsed sidebar sections ("realm:<realm>", "host:<realm>/<host>", "parked"), remembered.
    @Published var collapsed: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "sidebarCollapsed") ?? []) {
        didSet { UserDefaults.standard.set(Array(collapsed).sorted(), forKey: "sidebarCollapsed") }
    }

    func isCollapsed(_ key: String) -> Bool { collapsed.contains(key) }
    func toggleCollapsed(_ key: String) { if collapsed.contains(key) { collapsed.remove(key) } else { collapsed.insert(key) } }

    /// A realm's rows by machine, this machine first. Waiting rows are listed under 需要你 instead.
    func hostGroups(_ realm: String) -> [HostGroup] {
        let liveConvs = Set(externalSessions.map(\.conversation))
        let chats = self.chats.filter { $0.realm == realm && $0.phase != .needsPermission
            && ($0.isAlive || !liveConvs.contains($0.conversation ?? "")) }
        let local = externalSessions.filter { $0.realm == realm && !$0.isWaiting }
            .sorted { ($0.sortRank, -$0.statusSince) < ($1.sortRank, -$1.statusSince) }
        var groups: [HostGroup] = []
        if !chats.isEmpty || !local.isEmpty {
            groups.append(HostGroup(realm: realm, host: state?.host ?? "這台", local: true, chats: chats, sessions: local))
        }
        let others = remoteShown.filter { $0.realm == realm && !($0.isWaiting && !$0.isStale) }
        for host in Set(others.map(\.host)).sorted() {
            groups.append(HostGroup(realm: realm, host: host, local: false, chats: [], sessions: others.filter { $0.host == host }))
        }
        return groups
    }

    /// Selection tags in sidebar order, skipping collapsed sections (for ⌥⌘↑ / ⌥⌘↓).
    func sidebarOrder() -> [String] {
        var tags = chatsNeedingYou.map { "chat:\($0.id)" } + waiting.map { "conv:\($0.conversation)" }
            + remoteWaiting.map { "remote:\($0.remoteId)" }
        for realm in allRealms where !isCollapsed("realm:\(realm)") {
            for g in hostGroups(realm) where !isCollapsed(g.id) {
                tags += g.chats.map { "chat:\($0.id)" }
                tags += g.sessions.map { g.local ? "conv:\($0.conversation)" : "remote:\($0.remoteId)" }
            }
        }
        if !isCollapsed("parked") { tags += parked.map { "parked:\($0.id)" } }
        if showScratch { tags += scratchSessions.map { "conv:\($0.conversation)" } + scratchRemote.map { "remote:\($0.remoteId)" } }
        return tags
    }

    /// Moves the selection up (-1) or down (+1) the sidebar, from anywhere in the window.
    func selectAdjacent(_ step: Int) {
        let tags = sidebarOrder()
        guard !tags.isEmpty else { return }
        if let cur = selection, let i = tags.firstIndex(of: cur) {
            selection = tags[min(tags.count - 1, max(0, i + step))]
        } else {
            selection = step > 0 ? tags[0] : tags[tags.count - 1]
        }
    }

    // MARK: settings

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                self.error = "無法設定登入時開啟：\(error.localizedDescription)"
            }
            objectWillChange.send()
        }
    }
}
