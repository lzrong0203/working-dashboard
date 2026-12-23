import AppKit
import Foundation

struct RunResult {
    var status: Int32
    var out: String
    var err: String
    var ok: Bool { status == 0 }
    var text: String {
        [out, err].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

struct SBError: LocalizedError {
    var message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

private final class Buffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var string: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

/// Runs `wd` and `claude` the way a terminal would, without a shell in between.
///
/// Nothing listens on a port: every action is a local child process started by
/// the logged-in user. Commands always get an argument array, never a shell
/// string, so prompts and folder names can't be interpreted as shell syntax.
enum Runner {
    /// PATH and tool locations from the user's login shell (apps launched from
    /// Finder don't get ~/.local/bin and friends). Each value is tagged, so
    /// shell start-up noise or a missing tool can't shift one into another.
    static let toolchain: (path: String, wd: String?, claude: String?) = {
        let fallback = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let script = #"printf 'SB_PATH=%s\n' "$PATH"; printf 'SB_WD=%s\n' "$(command -v wd)"; printf 'SB_CLAUDE=%s\n' "$(command -v claude)""#
        let r = runSync(shell, ["-lc", script], env: baseEnv(path: fallback), timeout: 15)
        var found: [String: String] = [:]
        for line in r.out.split(separator: "\n") {
            for tag in ["SB_PATH", "SB_WD", "SB_CLAUDE"] where line.hasPrefix(tag + "=") {
                found[tag] = String(line.dropFirst(tag.count + 1))
            }
        }
        func tool(_ tag: String, _ name: String) -> String? {
            if let p = found[tag], p.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: p) { return p }
            let guess = "\(NSHomeDirectory())/.local/bin/\(name)"
            return FileManager.default.isExecutableFile(atPath: guess) ? guess : nil
        }
        let path = found["SB_PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        return (path, tool("SB_WD", "wd"), tool("SB_CLAUDE", "claude"))
    }()

    /// The app's own environment minus anything that would tie a child to the
    /// wrong session or realm: CLAUDE*/ANTHROPIC* (if the app was started from
    /// inside a Claude Code session) and WD_REALM (it outranks CLAUDE_CONFIG_DIR
    /// when wd picks a realm).
    static func baseEnv(path: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { k, _ in
            !k.hasPrefix("CLAUDE") && !k.hasPrefix("ANTHROPIC") && k != "WD_REALM" && k != "CODEX_SANDBOX"
        }
        env["PATH"] = path
        return env
    }

    static func env(for profile: ProfileInfo) -> [String: String] {
        var env = baseEnv(path: toolchain.path)
        if let dir = profile.launchConfigDir { env["CLAUDE_CONFIG_DIR"] = dir }
        env["WD_REALM"] = profile.realm
        return env
    }

    /// Runs a child and waits for it to *exit* (bounded by `timeout`). Output is
    /// collected while it runs; a grandchild that keeps the pipes open (e.g. the
    /// background service `claude --bg` may start) can't make us wait.
    static func runSync(_ exe: String, _ args: [String], cwd: String? = nil, env: [String: String], timeout: TimeInterval = 60,
                        input: Data? = nil) -> RunResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = env
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        let inPipe = input.map { _ in Pipe() }
        let writer = DispatchGroup()
        p.standardInput = inPipe ?? FileHandle.nullDevice
        let out = Buffer(), err = Buffer()
        let eof = DispatchGroup()
        for (pipe, buf) in [(outPipe, out), (errPipe, err)] {
            eof.enter()
            pipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; eof.leave() } else { buf.append(d) }
            }
        }
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return RunResult(status: -1, out: "", err: "無法執行 \(exe)：\(error.localizedDescription)")
        }
        if let inPipe, let input {
            // written off this thread, so the deadline below holds even if the child
            // stops reading; closing gives it EOF (a write error just ends early)
            DispatchQueue.global().async(group: writer) {
                try? inPipe.fileHandleForWriting.write(contentsOf: input)
                try? inPipe.fileHandleForWriting.close()
            }
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return RunResult(status: -2, out: out.string, err: "逾時（\(Int(timeout)) 秒）")
        }
        _ = eof.wait(timeout: .now() + 0.5)  // let the last chunks arrive
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        return RunResult(status: p.terminationStatus, out: out.string, err: err.string)
    }

    static func run(_ exe: String, _ args: [String], cwd: String? = nil, env: [String: String], timeout: TimeInterval = 60,
                    input: Data? = nil) async -> RunResult {
        await Task.detached { runSync(exe, args, cwd: cwd, env: env, timeout: timeout, input: input) }.value
    }

    static func claude(_ args: [String], cwd: String? = nil, profile: ProfileInfo, timeout: TimeInterval = 60) async -> RunResult {
        guard let exe = toolchain.claude else {
            return RunResult(status: -1, out: "", err: "找不到 claude。請先安裝 Claude Code，並確認在終端機打 claude 能開。")
        }
        return await run(exe, args, cwd: cwd, env: env(for: profile), timeout: timeout)
    }

    // MARK: background sessions

    /// `id` is the background job id (`claude stop/attach` take it); interactive rows may have none.
    struct Agent { var id: String?; var sessionId: String; var status: String; var kind: String }

    /// `claude agents --json`: running sessions (and, with `all`, finished background ones).
    static func agents(_ profile: ProfileInfo, all: Bool) async -> [Agent]? {
        let r = await claude(["agents", "--json"] + (all ? ["--all"] : []), profile: profile, timeout: 20)
        guard r.ok, let arr = try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [[String: Any]] else { return nil }
        return arr.compactMap { a in
            guard let sid = a["sessionId"] as? String else { return nil }
            return Agent(id: a["id"] as? String, sessionId: sid, status: a["status"] as? String ?? "", kind: a["kind"] as? String ?? "")
        }
    }

    /// Starts a background session; returns its short id.
    static func dispatch(profile: ProfileInfo, folder: String, name: String, prompt: String, remoteControl: Bool) async -> Result<String, Error> {
        var args = ["--bg", "--name", name]
        if remoteControl { args += ["--remote-control", name] }
        args += ["--", prompt]
        let res = parseBackgrounded(await claude(args, cwd: folder, profile: profile))
        Log.write("dispatch profile=\(profile.label) folder=\(folder) name=\(name) remote_control=\(remoteControl) -> \(Log.outcome(res))")
        return res
    }

    /// Stops the conversation if it is running and confirms it is gone. Refuses
    /// to stop busy work unless `force` (an explicit 停止).
    static func ensureStopped(_ t: Target, profile: ProfileInfo, force: Bool) async -> Result<Void, Error> {
        guard let running = await agents(profile, all: false) else {
            return .failure(SBError("查不到它現在的狀態，所以沒有動作。"))
        }
        guard let a = running.first(where: { $0.sessionId == t.sessionId }) else { return .success(()) }
        if !["background", "bg"].contains(a.kind) {
            return .failure(SBError("它正在終端機裡執行，總機不會去停它。請用「分出一份接著聊」，或先在那邊 /exit。"))
        }
        // without an explicit 停止, only stop work from a known resting state
        if !force && !["idle", "waiting"].contains(a.status) {
            return .failure(SBError("它正在工作（\(a.status)）。等它停下來再接手，或先按「停止」。"))
        }
        guard let jobId = a.id else { return .failure(SBError("查不到它的背景工作編號，所以沒有動作。")) }
        let r = await claude(["stop", jobId], cwd: t.cwd, profile: profile)
        if !r.ok { return .failure(SBError("停不下來：\(r.text.prefix(200))")) }
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if let now = await agents(profile, all: false), !now.contains(where: { $0.sessionId == t.sessionId }) {
                return .success(())
            }
        }
        return .failure(SBError("它還沒停下來，所以沒有送出（避免開出一份副本）。"))
    }

    /// Follow-up: make sure it isn't running, then wake it with the new prompt.
    /// No other flags -- with flags, `claude --resume` forks a copy.
    static func followUp(_ t: Target, profile: ProfileInfo, prompt: String) async -> Result<String, Error> {
        let res: Result<String, Error>
        switch await ensureStopped(t, profile: profile, force: false) {
        case .failure(let e): res = .failure(e)
        case .success: res = parseBackgrounded(await claude(["--bg", "--resume", t.sessionId, "--", prompt], cwd: t.cwd, profile: profile))
        }
        Log.write("follow-up profile=\(profile.label) session=\(t.sessionId) -> \(Log.outcome(res))")
        return res
    }

    static func stop(_ t: Target, profile: ProfileInfo) async -> Result<String, Error> {
        let res: Result<String, Error>
        switch await ensureStopped(t, profile: profile, force: true) {
        case .failure(let e): res = .failure(e)
        case .success: res = .success(String(t.sessionId.prefix(8)))
        }
        Log.write("stop profile=\(profile.label) session=\(t.sessionId) -> \(Log.outcome(res))")
        return res
    }

    /// `claude attach` in a new Terminal window, via a throwaway .command file
    /// (no Apple Events, so no automation permission is needed).
    static func attachInTerminal(_ t: Target, profile: ProfileInfo) async -> Result<String, Error> {
        guard let claudeExe = toolchain.claude else { return .failure(SBError("找不到 claude。")) }
        let id = await agents(profile, all: true)?.first(where: { $0.sessionId == t.sessionId })?.id ?? String(t.sessionId.prefix(8))
        if let want = t.configDir, want != profile.configDir { return .failure(SBError("帳號設定變了，無法確認是同一個帳號。")) }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Switchboard", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("attach-\(id).command")
        let cfg = profile.launchConfigDir.map { "export CLAUDE_CONFIG_DIR=\(shq($0))" } ?? "unset CLAUDE_CONFIG_DIR"
        let script = """
        #!/bin/zsh -l
        rm -f -- \(shq(file.path))
        cd -- \(shq(t.cwd)) || exit 1
        # shell start-up files may set account variables again: clear them here
        unset -m 'CLAUDE*' 'ANTHROPIC*' 2>/dev/null
        \(cfg)
        export WD_REALM=\(shq(profile.realm))
        exec \(shq(claudeExe)) attach \(shq(id))

        """
        do {
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch {
            return .failure(error)
        }
        let r = await run("/usr/bin/open", ["-a", "Terminal", file.path], env: baseEnv(path: toolchain.path))
        Log.write("attach profile=\(profile.label) id=\(id) -> \(r.ok ? "ok" : "failed")")
        return r.ok ? .success(id) : .failure(SBError(r.text))
    }

    /// Brings the Terminal tab a session runs in to the front, so you can type
    /// to it yourself. Only selects the tab; never types anything.
    static func focusTerminal(pid: Int) async -> Result<String, Error> {
        let ps = await run("/bin/ps", ["-o", "tty=", "-p", String(pid)], env: baseEnv(path: toolchain.path), timeout: 5)
        let tty = ps.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ps.ok, !tty.isEmpty, tty != "??" else { return .failure(SBError("它不在終端機裡（可能是背景 session）。")) }
        let script = """
        on run argv
          set target to item 1 of argv
          tell application "Terminal"
            repeat with w in windows
              repeat with t in tabs of w
                if tty of t is target then
                  set selected of t to true
                  set index of w to 1
                  activate
                  return "ok"
                end if
              end repeat
            end repeat
          end tell
          return "missing"
        end run
        """
        let r = await run("/usr/bin/osascript", ["-e", script, "/dev/\(tty)"], env: baseEnv(path: toolchain.path), timeout: 10)
        if r.ok && r.out.contains("ok") { return .success(tty) }
        if r.out.contains("missing") { return .failure(SBError("在 Terminal 裡找不到它的分頁（\(tty)），可能開在別的終端機程式。")) }
        return .failure(SBError(r.text.contains("-1743") ? "macOS 沒有允許總機控制 Terminal。到「系統設定 › 隱私權與安全性 › 自動化」打開。" : String(r.text.prefix(200))))
    }

    /// Types a message into the Terminal tab a session runs in, exactly as if
    /// you typed it there (Return included). Only while the session is idle and
    /// in the foreground of its tab: at a permission or question prompt that
    /// Return would pick an option, and with the session suspended it would go
    /// to the shell. The checks run right before typing, after Terminal access
    /// (whose first-use macOS dialog can take a while) is settled. `proceed`, if
    /// given, is asked last, right before typing: false stops it there (the
    /// caller was cancelled meanwhile). `unattended` (the app's own messages):
    /// also not while that tab is where your keys go -- the selected tab of
    /// Terminal's front window with Terminal in front -- since you may be typing
    /// there; it's a retry-later refusal. `precheck`, if given, runs once the
    /// tab is found and before the session's own checks (so slower checks don't
    /// widen the gap between those and typing); an error it returns stops it.
    static func sendToTerminal(sessionId: String, pid: Int, profile: ProfileInfo, text: String, unattended: Bool = false,
                               precheck: (@MainActor (_ tty: String) async -> Error?)? = nil,
                               proceed: (@MainActor () -> Bool)? = nil) async -> Result<Void, Error> {
        let payload = terminalPayload(text)
        guard !payload.isEmpty else { return .failure(SBError("沒有要送的內容。")) }
        let env = baseEnv(path: toolchain.path)
        let ps = await run("/bin/ps", ["-o", "tty=", "-p", String(pid)], env: env, timeout: 5)
        let tty = ps.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ps.ok, !tty.isEmpty, tty != "??" else { return .failure(SBError("它不在終端機裡，或已經結束了。")) }
        // 1. find the tab (this is where macOS asks for Terminal access the first time)
        let find = await run("/usr/bin/osascript", ["-e", terminalScript(send: false), "/dev/\(tty)"], env: env, timeout: 120)
        if !(find.ok && find.out.contains("ok")) { return .failure(terminalError(find, tty: tty)) }
        if let precheck, let why = await precheck(tty) { return .failure(why) }
        // 2. the session itself, now: same process, idle, and owning the terminal's foreground
        if let why = await terminalNotReady(sessionId: sessionId, pid: pid, profile: profile) { return .failure(why) }
        if let proceed, !(await proceed()) { return .failure(CancellationError()) }
        // 3. type it
        let r = await run("/usr/bin/osascript", ["-e", terminalScript(send: true), "/dev/\(tty)", payload] + (unattended ? ["unattended"] : []),
                          env: env, timeout: 10)
        if unattended, r.out.contains("focused") {
            return .failure(TerminalSendError("你正在那個 Terminal 分頁上，先不替你打。", retryLater: true))
        }
        guard r.ok && r.out.contains("ok") else { return .failure(terminalError(r, tty: tty)) }
        Log.write("sent to terminal session=\(sessionId) chars=\(payload.count)")
        return .success(())
    }

    /// Same options as wd's own ssh transport, so the agent's connection to that
    /// machine is reused (no new login, no new TCP connection).
    static let sshOptions = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ControlMaster=auto",
                             "-o", "ControlPath=~/.ssh/wd-%C", "-o", "ControlPersist=10m",
                             "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
                             "-o", "ClearAllForwardings=yes"]

    /// Types a message into a session on another machine: `wd type` runs there
    /// (over ssh) and does every check next to the session -- same session,
    /// idle, foreground of its tmux pane -- before pasting it and pressing Enter.
    static func sendRemote(targets: [String], wdCommand: String, pid: Int, sessionId: String, text: String) async -> Result<Void, Error> {
        guard !terminalPayload(text).isEmpty else { return .failure(TerminalSendError("沒有要送的內容。")) }
        // remote command words: plain tokens only (the remote shell parses them)
        let isToken = { (s: String) in !s.isEmpty && s.allSatisfy { $0.isLetter || $0.isNumber || "-_~./".contains($0) } }
        // an ssh destination (alias, user@host, [v6]): just never an option or a second word
        let isDestination = { (s: String) in !s.isEmpty && !s.hasPrefix("-") && !s.contains { $0.isWhitespace || $0.isNewline } }
        guard isToken(wdCommand), isToken(sessionId), pid > 0 else { return .failure(TerminalSendError("這個 session 的資料不完整，沒有送出。")) }
        let env = baseEnv(path: toolchain.path)
        // pick a route that answers first, with nothing sent; the message then goes
        // over that one only (after it's sent, an error is ambiguous, never retried)
        var route: String?
        var lastError = "沒有設定怎麼連到那台機器。"
        for target in targets where isDestination(target) {
            let probe = await run("/usr/bin/ssh", sshOptions + [target, "true"], env: env, timeout: 20)
            if probe.ok { route = target; break }
            lastError = "連不上 \(target)：\(probe.text.prefix(160))"
        }
        guard let target = route else { return .failure(TerminalSendError(lastError)) }
        let r = await run("/usr/bin/ssh", sshOptions + [target, wdCommand, "type", "--pid", String(pid), "--session", sessionId],
                          env: env, timeout: 30, input: Data(text.utf8))
        let msg = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        switch r.status {
        case 0:
            Log.write("sent to remote session=\(sessionId) via=\(target) chars=\(text.count)")
            return .success(())
        case 3:
            return .failure(TerminalSendError(msg.isEmpty ? "它正在忙。" : msg, retryLater: true))
        case 255, -2:
            return .failure(TerminalSendError("連線中斷或逾時，不確定有沒有送出，請到那台機器上確認。"))
        default:
            if msg.contains("invalid choice") || r.err.contains("invalid choice") {
                return .failure(TerminalSendError("那台機器的 wd 太舊，還沒有 `wd type`，請先更新它。"))
            }
            return .failure(TerminalSendError(msg.isEmpty ? String(r.text.prefix(200)) : msg))
        }
    }

    /// Why typing was refused; `retryLater` when the session is just busy (the
    /// message can wait in the queue).
    struct TerminalSendError: LocalizedError {
        let message: String
        var retryLater = false
        init(_ message: String, retryLater: Bool = false) { self.message = message; self.retryLater = retryLater }
        var errorDescription: String? { message }
    }

    /// The text as it will be typed: only characters that would steer the
    /// terminal are removed (C0/C1 controls other than tab and newline, DEL),
    /// and it always goes in as one bracketed paste: a line break doesn't send
    /// early, a tab isn't taken as a key, and the Return that follows is a key of
    /// its own. Typed raw, a long line arrives in one burst with its Return, Claude
    /// Code takes the burst for a paste and the Return becomes part of it: the
    /// text stays in the input box, unsent. Empty if nothing is left.
    static func terminalPayload(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let kept = String(String.UnicodeScalarView(normalized.unicodeScalars.filter { u in
            u == "\n" || u == "\t" || !(u.value < 0x20 || (0x7F...0x9F).contains(u.value))
        }))
        guard !kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        return "\u{1B}[200~\(kept)\u{1B}[201~"
    }

    /// Why a terminal session can't take typed input right now (nil when it can):
    /// read from its own status file and the terminal's foreground process group.
    private static func terminalNotReady(sessionId: String, pid: Int, profile: ProfileInfo) async -> TerminalSendError? {
        let file = URL(fileURLWithPath: (profile.configDir as NSString).expandingTildeInPath)
            .appendingPathComponent("sessions").appendingPathComponent("\(pid).json")
        func status() -> String? {
            guard let data = try? Data(contentsOf: file),
                  let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  info["sessionId"] as? String == sessionId else { return nil }
            return info["status"] as? String ?? ""
        }
        guard var current = status() else { return TerminalSendError("這個 session 已經結束或換了，沒有送出。") }
        if current == "busy", await turnOver(configDir: profile.configDir, sessionId: sessionId) {
            // the turn is over, only background agents run (Claude Code still says busy);
            // read the status again so a prompt that appeared meanwhile still counts
            guard let again = status() else { return TerminalSendError("這個 session 已經結束或換了，沒有送出。") }
            current = again == "busy" ? "idle" : again
        }
        switch current {
        case "idle", "shell": break  // at its prompt ("shell": a background command is still running)
        case "waiting": return TerminalSendError("它正在等你回覆權限或問題。", retryLater: true)
        case "busy": return TerminalSendError("它正在工作。", retryLater: true)
        case let other: return TerminalSendError("它現在不在等輸入（\(other)），這則沒有送出。")
        }
        let ps = await run("/bin/ps", ["-o", "pgid=,tpgid=", "-p", String(pid)], env: baseEnv(path: toolchain.path), timeout: 5)
        let ids = ps.out.split(whereSeparator: \.isWhitespace).map(String.init)
        guard ps.ok, ids.count == 2, ids[0] == ids[1] else {
            return TerminalSendError("它現在不在那個終端機分頁的前景（可能被暫停了），這則沒有送出。")
        }
        return nil
    }

    private static func turnOver(configDir: String, sessionId: String) async -> Bool {
        await Task.detached {
            Transcript.onlyFile(configDir: configDir, sessionId: sessionId).map(Transcript.turnEnded) ?? false
        }.value
    }

    private static func terminalScript(send: Bool) -> String {
        // with a third argument ("unattended"): not into the tab your keys go to
        let typing = !send ? "" : """
                  if (count of argv) > 2 and frontmost then
                    if tty of selected tab of window 1 is target then return "focused"
                  end if
                  do script (item 2 of argv) in t
        """
        return """
        on run argv
          set target to item 1 of argv
          tell application "Terminal"
            repeat with w in windows
              repeat with t in tabs of w
                if tty of t is target then
        \(typing)
                  return "ok"
                end if
              end repeat
            end repeat
          end tell
          return "missing"
        end run
        """
    }

    /// The status Claude Code reports for that process right now, from its own
    /// sessions/<pid>.json, if it still runs that conversation (nil otherwise).
    static func liveStatus(sessionId: String, pid: Int, configDir: String) -> String? {
        let file = URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath)
            .appendingPathComponent("sessions").appendingPathComponent("\(pid).json")
        guard let data = try? Data(contentsOf: file),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              info["sessionId"] as? String == sessionId else { return nil }
        return info["status"] as? String ?? ""
    }

    /// The text a Terminal tab shows now (`ttys015` or `/dev/ttys015`), nil if
    /// it can't be read. By index: `contents of` a loop variable gives back the
    /// reference, not the text.
    static func visibleText(tty: String) async -> String? {
        let target = tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
        let script = """
        on run argv
          set target to item 1 of argv
          tell application "Terminal"
            repeat with wi from 1 to count of windows
              repeat with ti from 1 to count of tabs of window wi
                if tty of tab ti of window wi is target then return "ok:" & (contents of tab ti of window wi)
              end repeat
            end repeat
          end tell
          return "missing"
        end run
        """
        let r = await run("/usr/bin/osascript", ["-e", script, target], env: baseEnv(path: toolchain.path), timeout: 10)
        guard r.ok, r.out.hasPrefix("ok:") else { return nil }
        return String(r.out.dropFirst(3))
    }

    private static func terminalError(_ r: RunResult, tty: String) -> Error {
        if r.out.contains("missing") { return SBError("在 Terminal 裡找不到它的分頁（\(tty)），可能開在別的終端機程式。") }
        return SBError(r.text.contains("-1743") ? "macOS 沒有允許總機控制 Terminal。到「系統設定 › 隱私權與安全性 › 自動化」打開。"
                       : String(r.text.prefix(200)))
    }

    /// Opens the session's Remote Control page in the browser profile set for
    /// its realm ([view] browser + browser_profiles, as wd's opener does).
    /// Returns an error message, or nil when it opened. A realm with a browser
    /// profile never falls back to the default browser (that could put a work
    /// session into a personal browser).
    @discardableResult
    static func openRemoteControl(bridge: String, realm: String, state: LocalState) -> String? {
        guard !bridge.isEmpty, let url = URL(string: "https://claude.ai/code/\(bridge)") else { return "沒有 Remote Control 連結。" }
        if let bp = state.browserProfiles[realm], !bp.isEmpty {
            let r = runSync("/usr/bin/open", ["-na", state.browser, "--args", "--profile-directory=\(bp)", url.absoluteString],
                            env: baseEnv(path: toolchain.path), timeout: 10)
            return r.ok ? nil : "打不開 \(state.browser) 的「\(bp)」設定檔：\(r.text.prefix(160))"
        }
        NSWorkspace.shared.open(url)
        return nil
    }

    static func parseBackgrounded(_ r: RunResult) -> Result<String, Error> {
        let text = r.text
        if let m = text.range(of: #"backgrounded · [0-9a-f]{6,}"#, options: .regularExpression) {
            return .success(String(text[m].split(separator: "·").last ?? "").trimmingCharacters(in: .whitespaces))
        }
        if text.contains("Workspace not trusted") {
            return .failure(SBError("這個帳號還沒信任這個資料夾。請先在終端機進到那個資料夾、用這個帳號開一次 claude，按「信任」後再送。"))
        }
        return .failure(SBError(text.isEmpty ? "claude 沒有回應（代碼 \(r.status)）" : String(text.prefix(400))))
    }

    static func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

/// Keeps one `wd sessions --watch` child running and hands every state line to
/// the store. A newline on its stdin asks for an immediate re-read; the child
/// exits on its own when our end of the pipe closes (e.g. the app quits).
@MainActor
final class Watcher {
    var onState: (LocalState) -> Void = { _ in }
    var onError: (String) -> Void = { _ in }
    private var proc: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var errTail = ""
    private var backoff: TimeInterval = 2

    func start() {
        guard proc == nil else { return }
        guard let wd = Runner.toolchain.wd else {
            onError("找不到 wd。請先安裝 working-dashboard（README 有步驟），再重新打開總機。")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: wd)
        p.arguments = ["sessions", "--watch", "--interval", "5"]
        p.environment = Runner.baseEnv(path: Runner.toolchain.path)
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
            Task { @MainActor in self?.errTail = String(String(decoding: d, as: UTF8.self).suffix(400)) }
        }
        p.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            Task { @MainActor in self?.exited(code) }
        }
        do {
            try p.run()
            proc = p
            input = inPipe.fileHandleForWriting
        } catch {
            onError("無法啟動 wd：\(error.localizedDescription)")
        }
    }

    func poke() {
        guard let input else { start(); return }
        try? input.write(contentsOf: Data("\n".utf8))
    }

    private func consume(_ d: Data) {
        buffer.append(d)
        let dec = JSONDecoder()
        dec.keyDecodingStrategy = .convertFromSnakeCase
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty else { continue }
            do {
                onState(try dec.decode(LocalState.self, from: line))
                backoff = 2
            } catch {
                onError("看不懂 wd 的輸出：\(error.localizedDescription)")
            }
        }
    }

    private func exited(_ code: Int32) {
        proc = nil
        input = nil
        buffer.removeAll()
        let detail = errTail.trimmingCharacters(in: .whitespacesAndNewlines)
        onError("wd 停止了（代碼 \(code)）\(detail.isEmpty ? "" : "：\(detail)")。\(Int(backoff)) 秒後重試。")
        Log.write("watcher exited code=\(code) \(detail.prefix(200))")
        let wait = backoff
        backoff = min(backoff * 2, 60)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            self.start()
        }
    }
}

/// Action log at ~/Library/Logs/Switchboard.log: what was started where, and
/// how it went. Prompt text is never written (work prompts stay out of files).
enum Log {
    static let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/Switchboard.log")
    private static let queue = DispatchQueue(label: "switchboard.log")

    static func write(_ s: String) {
        let line = ISO8601DateFormatter().string(from: Date()) + " " + s.replacingOccurrences(of: "\n", with: " ⏎ ") + "\n"
        queue.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    static func stamp(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }

    static func outcome<T>(_ r: Result<T, Error>) -> String {
        switch r {
        case .success(let v): return "ok \(v)"
        case .failure(let e): return "failed: \(e.localizedDescription.prefix(200))"
        }
    }
}
