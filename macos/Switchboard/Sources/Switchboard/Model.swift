import Foundation

/// What `wd sessions --json` prints: this machine's sessions plus how to start new ones.
struct LocalState: Decodable {
    var host: String
    var profiles: [ProfileInfo]
    var views: [String: Int]
    var browser: String
    var browserProfiles: [String: String]
    var realmLabels: [String: String]
    /// realm -> how to reach its hub machine (ssh targets, its wd): for typing into sessions there
    var hubs: [String: HubRoute] = [:]
    var sessions: [Session]

    enum CodingKeys: String, CodingKey { case host, profiles, views, browser, browserProfiles, realmLabels, hubs, sessions }

    init(host: String, profiles: [ProfileInfo], views: [String: Int], browser: String = "Google Chrome",
         browserProfiles: [String: String] = [:], realmLabels: [String: String], sessions: [Session]) {
        self.host = host
        self.profiles = profiles
        self.views = views
        self.browser = browser
        self.browserProfiles = browserProfiles
        self.realmLabels = realmLabels
        self.sessions = sessions
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        profiles = try c.decodeIfPresent([ProfileInfo].self, forKey: .profiles) ?? []
        views = try c.decodeIfPresent([String: Int].self, forKey: .views) ?? [:]
        browser = try c.decodeIfPresent(String.self, forKey: .browser) ?? "Google Chrome"
        browserProfiles = try c.decodeIfPresent([String: String].self, forKey: .browserProfiles) ?? [:]
        realmLabels = try c.decodeIfPresent([String: String].self, forKey: .realmLabels) ?? [:]
        hubs = (try? c.decodeIfPresent([String: HubRoute].self, forKey: .hubs)) ?? [:]
        sessions = try c.decodeIfPresent([Session].self, forKey: .sessions) ?? []
    }

    func profile(_ label: String) -> ProfileInfo? { profiles.first { $0.label == label } }

    func realmLabel(_ realm: String) -> String { realmLabels[realm] ?? realm }

    /// realms in the order their first profile appears in the config
    var realms: [String] {
        var seen: [String] = []
        for p in profiles where !seen.contains(p.realm) { seen.append(p.realm) }
        return seen
    }
}

struct HubRoute: Decodable, Hashable {
    var targets: [String]
    var cmd: String
}

struct ProfileInfo: Decodable, Identifiable, Hashable {
    var label: String
    var realm: String
    var configDir: String
    /// nil = start `claude` with CLAUDE_CONFIG_DIR unset (the default profile)
    var launchConfigDir: String?
    var trustedDirs: [String]
    var id: String { label }
}

struct Session: Decodable, Identifiable, Hashable {
    var key: String
    var host: String = ""
    var profile: String
    var realm: String
    var pid: Int
    var sessionId: String
    var name: String
    var kind: String
    var status: String
    var statusDetail: String
    var statusSince: Int64
    /// when this process started (ms since 1970; 0 if unknown)
    var startedAt: Int64 = 0
    var cwd: String
    var bridgeSessionId: String
    var aiTitle: String
    var awaySummary: String
    var awaySummaryAt: Int64
    var lastReply: String
    var lastReplyAt: Int64
    var lastPrompt: String = ""
    /// hub only: seconds since this session's machine last reported
    var sourceAgeS: Double = 0
    /// local transcript file (only for this machine's sessions)
    var transcript: String = ""
    /// tmux pane it runs in ("session:@window.%pane"), if any
    var tmux: String = ""
    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key, host, profile, realm, pid, sessionId, name, kind, status, statusDetail, statusSince, startedAt, cwd,
             bridgeSessionId, aiTitle, awaySummary, awaySummaryAt, lastReply, lastReplyAt, lastPrompt, transcript, sourceAgeS, tmux
    }

    init(profile: String, realm: String, sessionId: String, name: String, kind: String = "interactive",
         status: String, statusDetail: String = "", minutesAgo: Int = 0, cwd: String,
         bridge: String = "", recap: String = "") {
        key = "demo/\(profile)/\(sessionId)"
        self.profile = profile
        self.realm = realm
        pid = kind == "interactive" ? 1 : 0  // a terminal session needs a pid to show its composer
        self.sessionId = sessionId
        self.name = name
        self.kind = kind
        self.status = status
        self.statusDetail = statusDetail
        statusSince = Int64((Date().timeIntervalSince1970 - Double(minutesAgo * 60)) * 1000)
        self.cwd = cwd
        bridgeSessionId = bridge
        aiTitle = ""
        awaySummary = ""
        awaySummaryAt = 0
        lastReply = recap
        lastReplyAt = statusSince
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func s(_ k: CodingKeys) throws -> String { try c.decodeIfPresent(String.self, forKey: k) ?? "" }
        func n(_ k: CodingKeys) throws -> Int64 { try c.decodeIfPresent(Int64.self, forKey: k) ?? 0 }
        key = try s(.key)
        host = try s(.host)
        lastPrompt = try s(.lastPrompt)
        transcript = try s(.transcript)
        tmux = try s(.tmux)
        sourceAgeS = (try? c.decodeIfPresent(Double.self, forKey: .sourceAgeS)) ?? 0
        profile = try s(.profile)
        realm = try s(.realm)
        pid = try c.decodeIfPresent(Int.self, forKey: .pid) ?? 0
        sessionId = try s(.sessionId)
        name = try s(.name)
        kind = try s(.kind)
        status = try s(.status)
        statusDetail = try s(.statusDetail)
        statusSince = try n(.statusSince)
        startedAt = try n(.startedAt)
        cwd = try s(.cwd)
        bridgeSessionId = try s(.bridgeSessionId)
        aiTitle = try s(.aiTitle)
        awaySummary = try s(.awaySummary)
        awaySummaryAt = try n(.awaySummaryAt)
        lastReply = try s(.lastReply)
        lastReplyAt = try n(.lastReplyAt)
    }

    /// Stable identity across stop/resume (the pid changes, the conversation doesn't).
    var conversation: String { "\(profile)|\(sessionId)" }
    /// Where typed text goes: the conversation on this machine (a transcript can be
    /// resumed on two machines; their drafts and queues must stay apart).
    var outboxKey: String { "\(host)|\(conversation)" }
    var isBackground: Bool { kind == "bg" || kind == "background" }
    var isWaiting: Bool { status == "waiting" }
    var folderName: String { (cwd as NSString).lastPathComponent }

    var title: String {
        if !name.isEmpty { return name }
        if !aiTitle.isEmpty { return aiTitle }
        if !folderName.isEmpty { return folderName }
        return sessionId.isEmpty ? "session \(pid)" : "session \(sessionId.prefix(8))"
    }

    /// a remote machine that stopped reporting (asleep, offline): its status may be old
    var isStale: Bool { sourceAgeS > 180 }
    /// stable id for a remote row across hubs and pid changes
    var remoteId: String { "\(realm)|\(host)|\(sessionId.isEmpty ? key : sessionId)" }

    /// The newer of Claude's away summary and its last reply (as the web board does).
    var recap: String {
        if awaySummary.isEmpty { return lastReply }
        if lastReply.isEmpty { return awaySummary }
        return awaySummaryAt >= lastReplyAt ? awaySummary : lastReply
    }

    /// At its prompt, so typed text is a new message: idle, or idle with
    /// background work still running. wd shows both as busy: "shell" (Claude
    /// Code's status for a background command) and "background" (its turn has
    /// ended, but Claude Code says busy while background agents run).
    var acceptsInput: Bool { status == "idle" || (status == "busy" && Self.backgroundOnly.contains(statusDetail)) }
    /// Claude itself is working on a turn (not just background work).
    var isWorking: Bool { status == "busy" && !Self.backgroundOnly.contains(statusDetail) }
    private static let backgroundOnly: Set<String> = ["shell", "background"]

    var statusText: String {
        switch status {
        case "waiting": return statusDetail.isEmpty ? "等你回覆" : "等你：\(statusDetail)"
        case "busy" where statusDetail == "shell": return "閒置（背景指令還在跑）"
        case "busy" where statusDetail == "background": return "閒置（背景子代理還在跑）"
        case "busy": return "工作中"
        case "idle": return "閒置"
        default: return status
        }
    }

    var sortRank: Int {
        switch status {
        case "waiting": return 0
        case "busy": return 1
        case "idle": return 2
        default: return 3
        }
    }
}

/// A conversation that is no longer running but can be continued.
struct ParkedSession: Codable, Identifiable, Hashable {
    var profile: String
    var realm: String
    var sessionId: String
    var name: String
    var cwd: String
    var stoppedAt: Date?
    /// the account's config dir when it was seen: a label alone could later
    /// point at a different account
    var configDir: String? = nil
    var id: String { "\(profile)|\(sessionId)" }
    var folderName: String { (cwd as NSString).lastPathComponent }
    var title: String { name.isEmpty ? folderName : name }
}

/// What the follow-up window and the session actions need, live or parked.
struct Target {
    var configDir: String? = nil
    var profile: String
    var realm: String
    var sessionId: String
    var title: String
    var cwd: String
    var status: String  // live status, or "stopped"
    var recap: String

    init(profile: String, realm: String, sessionId: String, title: String, cwd: String, status: String, recap: String, configDir: String?) {
        self.profile = profile; self.realm = realm; self.sessionId = sessionId; self.title = title
        self.cwd = cwd; self.status = status; self.recap = recap; self.configDir = configDir
    }

    init(_ s: Session) {
        profile = s.profile; realm = s.realm; sessionId = s.sessionId; title = s.title
        cwd = s.cwd; status = s.status; recap = s.recap
    }

    init(_ p: ParkedSession) {
        configDir = p.configDir
        profile = p.profile; realm = p.realm; sessionId = p.sessionId; title = p.title
        cwd = p.cwd; status = "stopped"; recap = ""
    }
}

/// Whether `folder` (symlinks resolved) is a folder this account trusts, or
/// inside one. `claude -p` skips the trust prompt, so the app checks this itself.
func isTrusted(_ folder: String, by profile: ProfileInfo) -> Bool {
    let real = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
    return profile.trustedDirs.contains { root in
        let r = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        return real == r || real.hasPrefix(r.hasSuffix("/") ? r : r + "/")
    }
}

func relativeTime(ms: Int64) -> String {
    guard ms > 0 else { return "" }
    return relativeTime(Date(timeIntervalSince1970: Double(ms) / 1000))
}

func relativeTime(_ d: Date) -> String {
    let s = max(0, Int(Date().timeIntervalSince(d)))
    if s < 60 { return "剛剛" }
    if s < 3600 { return "\(s / 60) 分鐘前" }
    if s < 86400 { return "\(s / 3600) 小時前" }
    return "\(s / 86400) 天前"
}
