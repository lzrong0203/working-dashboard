import Foundation

/// A conversation the app talks to directly, through Claude Code's stream-json
/// mode (the protocol the Agent SDK uses):
///
///   claude -p --input-format stream-json --output-format stream-json --verbose
///          --permission-prompt-tool stdio [--resume <id> [--fork-session]]
///
/// Messages go in as JSON lines on stdin; replies, tool calls and permission
/// requests (`control_request` / `can_use_tool`) come back on stdout. The
/// process belongs to the app: quitting the app ends it, and the conversation
/// can be resumed later.
@MainActor
final class ChatSession: ObservableObject, Identifiable {
    enum Phase: Equatable { case starting, working, needsPermission, idle, ended(String) }

    struct Permission: Identifiable {
        var id: String
        var tool: String
        var rawTool: String = ""
        var summary: String
        var detail: String
        var input: [String: Any]
        var suggestions: Any?

        /// Only suggestions scoped to this session: anything aimed at a settings
        /// file would outlive the conversation the button promises to limit it to.
        var sessionSuggestions: [[String: Any]]? {
            let list = (suggestions as? [[String: Any]] ?? []).filter { ($0["destination"] as? String) == "session" }
            return list.isEmpty ? nil : list
        }
    }

    let id = UUID().uuidString
    let profile: ProfileInfo
    let cwd: String
    @Published var title: String
    @Published private(set) var sessionId: String?
    @Published private(set) var items: [ChatItem] = []
    @Published private(set) var streaming = ""
    @Published private(set) var phase: Phase = .starting
    /// pending permission requests, oldest first; the card shows the first
    @Published private(set) var permissions: [Permission] = []
    var permission: Permission? { permissions.first }
    @Published private(set) var lastActivity = Date()
    /// per-conversation composer draft (kept when you switch away)
    @Published var draft = ""
    /// sent while Claude was busy: goes out as soon as this turn is over
    @Published var queued: String?
    /// a turn finished while you weren't looking at this conversation
    @Published var unread = false
    var isSelected: () -> Bool = { false }

    var onPhaseChange: (ChatSession) -> Void = { _ in }
    var onSessionId: (ChatSession) -> Void = { _ in }
    private var proc: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var errTail = ""
    private var seq = 0

    var conversation: String? { sessionId.map { "\(profile.label)|\($0)" } }
    var realm: String { profile.realm }
    var isAlive: Bool { proc != nil }

    init(profile: ProfileInfo, cwd: String, title: String, history: [ChatItem] = [], sessionId: String? = nil) {
        self.profile = profile
        self.cwd = cwd
        self.title = title
        self.items = history
        self.sessionId = sessionId
    }

    /// Starts the process. `resume` continues a saved conversation; `fork`
    /// continues it as a new copy (the original stays untouched).
    func start(resume: String? = nil, fork: Bool = false, name: String? = nil, permissionMode: String? = nil) {
        guard proc == nil else { return }
        guard let exe = Runner.toolchain.claude else { setPhase(.ended("找不到 claude")); return }
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--permission-prompt-tool", "stdio"]
        if let resume {
            args += ["--resume", resume]
            if fork { args.append("--fork-session") }
        } else if let name {
            args += ["--name", name]
        }
        if let permissionMode { args += ["--permission-mode", permissionMode] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = Runner.env(for: profile)
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            Task { @MainActor in self?.consume(d) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            Task { @MainActor in self?.errTail = String(String(decoding: d, as: UTF8.self).suffix(500)) }
        }
        p.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            Task { @MainActor in self?.exited(code) }
        }
        do {
            try p.run()
            proc = p
            input = inPipe.fileHandleForWriting
            setPhase(.idle)
            Log.write("chat start profile=\(profile.label) folder=\(cwd) resume=\(resume ?? "-") fork=\(fork)")
        } catch {
            setPhase(.ended("無法啟動 claude：\(error.localizedDescription)"))
        }
    }

    /// false when it couldn't be written (the conversation has ended).
    @discardableResult
    func send(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if proc == nil { start(resume: sessionId) }
        guard proc != nil, write(["type": "user", "message": ["role": "user", "content": t]]) else {
            if case .ended = phase {} else { setPhase(.ended("送不出去：claude 沒有在執行")) }
            return false
        }
        seq += 1
        items.append(ChatItem(id: "local-\(seq)", kind: .user, text: t))
        setPhase(.working)
        return true
    }

    /// Answers the pending permission request. `always` also applies Claude
    /// Code's own suggestion (e.g. allow this kind of edit for the session).
    func answer(id: String, allow: Bool, always: Bool = false, reason: String = "") {
        // only the request the card showed: if it was cancelled meanwhile, ignore the click
        guard let p = permissions.first(where: { $0.id == id }) else { return }
        var response: [String: Any]
        if allow {
            response = ["behavior": "allow", "updatedInput": p.input]
            if always, let s = p.sessionSuggestions { response["updatedPermissions"] = s }
        } else {
            response = ["behavior": "deny", "message": reason.isEmpty ? "使用者在總機拒絕了這個動作。" : reason]
        }
        guard write(["type": "control_response", "response": ["subtype": "success", "request_id": p.id, "response": response]]) else {
            undelivered(); return
        }
        seq += 1
        items.append(ChatItem(id: "perm-\(seq)", kind: .notice,
                              text: allow ? (always ? "已允許（這段對話都允許）：\(p.summary)" : "已允許：\(p.summary)") : "已拒絕：\(p.summary)"))
        resolve(p.id)
    }

    /// Answers an AskUserQuestion request with the chosen option labels
    /// (question text -> label; several labels joined for multi-select).
    func answerQuestions(id: String, _ answers: [String: String]) {
        guard let p = permissions.first(where: { $0.id == id }) else { return }
        var input = p.input
        input["answers"] = answers
        guard write(["type": "control_response", "response": ["subtype": "success", "request_id": p.id,
                                                               "response": ["behavior": "allow", "updatedInput": input]]]) else {
            undelivered(); return
        }
        seq += 1
        items.append(ChatItem(id: "ans-\(seq)", kind: .notice, text: "你回答了：" + answers.values.joined(separator: "；")))
        resolve(p.id)
    }

    func interrupt() {
        seq += 1
        write(["type": "control_request", "request_id": "sb-\(seq)", "request": ["subtype": "interrupt"]])
    }

    /// Ends the process; the conversation stays saved and can be resumed.
    /// Ends the conversation's process: interrupts a running turn, closes stdin,
    /// and terminates the child if it hasn't exited after a few seconds. The
    /// conversation stays saved and can be resumed.
    func close() {
        if phase == .working || phase == .needsPermission { interrupt() }
        try? input?.close()
        input = nil
        guard let p = proc else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if p.isRunning { p.terminate() }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
    }

    private func undelivered() {
        seq += 1
        items.append(ChatItem(id: "undelivered-\(seq)", kind: .error, text: "你的回覆沒有送到 Claude：它已經結束了。"))
    }

    /// For app shutdown: stop the child before returning (bounded, about 2 s).
    func closeNow() {
        guard let p = proc else { return }
        if phase == .working || phase == .needsPermission { interrupt() }
        try? input?.close()
        input = nil
        func waitExit(_ seconds: Double) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while p.isRunning && Date() < end { usleep(50_000) }
            return !p.isRunning
        }
        if waitExit(1.0) { return }
        p.terminate()
        if waitExit(1.0) { return }
        kill(p.processIdentifier, SIGKILL)
    }

    private func resolve(_ id: String) {
        permissions.removeAll { $0.id == id }
        setPhase(permissions.isEmpty ? .working : .needsPermission)
    }

    /// Demo mode only: show a canned conversation without starting claude.
    func seedForDemo(permission: Permission?, phase: Phase) {
        permissions = permission.map { [$0] } ?? []
        self.phase = phase
    }

    // MARK: protocol

    @discardableResult
    private func write(_ obj: [String: Any]) -> Bool {
        guard let input, let d = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        do { try input.write(contentsOf: d + Data("\n".utf8)); return true } catch { return false }
    }

    private func consume(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(obj)
        }
    }

    private func handle(_ ev: [String: Any]) {
        lastActivity = Date()
        switch ev["type"] as? String {
        case "system":
            if ev["subtype"] as? String == "init", let sid = ev["session_id"] as? String, sid != sessionId {
                sessionId = sid
                onSessionId(self)
            }
        case "stream_event":
            if let e = ev["event"] as? [String: Any], e["type"] as? String == "content_block_delta",
               let delta = e["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
               let t = delta["text"] as? String {
                streaming += t
                if phase != .working { setPhase(.working) }
            }
        case "assistant", "user":
            if ev["type"] as? String == "assistant" { streaming = "" }
            // our own user messages are already shown; keep tool results
            let rows = Transcript.parse(ev, fallbackId: "s\(items.count)").filter { $0.kind != .user }
            items += rows
        case "control_request":
            guard let req = ev["request"] as? [String: Any], req["subtype"] as? String == "can_use_tool",
                  let rid = ev["request_id"] as? String, !permissions.contains(where: { $0.id == rid }) else { return }
            let tool = req["tool_name"] as? String ?? "tool"
            let input = req["input"] as? [String: Any] ?? [:]
            let summary = (req["description"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Transcript.toolSummary(tool, input)
            permissions.append(Permission(id: rid, tool: req["display_name"] as? String ?? tool, rawTool: tool, summary: summary,
                                          detail: Transcript.compactJSON(input, limit: nil), input: input,
                                          suggestions: req["permission_suggestions"]))
            setPhase(.needsPermission)
        case "control_cancel_request":
            if let rid = ev["request_id"] as? String, permissions.contains(where: { $0.id == rid }) {
                permissions.removeAll { $0.id == rid }
                setPhase(permissions.isEmpty ? .working : .needsPermission)
            }
        case "result":
            streaming = ""
            if let sub = ev["subtype"] as? String, sub != "success" {
                seq += 1
                items.append(ChatItem(id: "res-\(seq)", kind: .error, text: "這一輪沒有正常結束（\(sub)）"))
            }
            if permissions.isEmpty { setPhase(.idle) }
            if !isSelected() { unread = true }
        default:
            break
        }
    }

    private func exited(_ code: Int32) {
        proc = nil
        input = nil
        permissions = []
        streaming = ""
        let detail = errTail.trimmingCharacters(in: .whitespacesAndNewlines)
        setPhase(.ended(code == 0 ? "已結束" : "claude 結束了（代碼 \(code)）\(detail.isEmpty ? "" : "：\(detail.prefix(200))")"))
        Log.write("chat end profile=\(profile.label) session=\(sessionId ?? "-") code=\(code)")
    }

    private func setPhase(_ p: Phase) {
        guard phase != p else { return }
        phase = p
        onPhaseChange(self)
        if p == .idle, let q = queued {
            queued = nil
            if !send(q) { keepUnsent(q) }
        } else if case .ended = p, let q = queued {
            queued = nil
            keepUnsent(q)
        }
    }

    /// Never lose a queued message: it goes back into the box (the conversation
    /// has ended, so the box is hidden until you reconnect, which carries it over).
    private func keepUnsent(_ q: String) {
        draft = draft.isEmpty ? q : q + "\n" + draft
    }

    /// Sends now, or queues for the end of the turn while Claude is busy
    /// (several queued messages go out together, like Claude Code's own queue).
    func sendOrQueue(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if phase == .idle || phase == .starting {
            send(t)
        } else if case .ended = phase {
            send(t)  // restarts the conversation
        } else {
            queued = queued.map { $0 + "\n" + t } ?? t
        }
    }
}
