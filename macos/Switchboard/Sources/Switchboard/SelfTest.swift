import AppKit
import Foundation

/// `Switchboard --selftest <folder> [profile]`: runs the real chat engine once
/// without UI -- a reply, then a permission request that gets denied -- prints
/// what happened and exits (0 = passed). Used to check a build end to end.
/// `--selftest-terminal <sessionId>` instead types a two-line message into a
/// running terminal session (start a throwaway one first) and checks that its
/// transcript received it as one message.
@MainActor
enum SelfTest {
    static var requested: Bool { Launch.args.contains("--selftest") || Launch.args.contains("--selftest-terminal") }

    static func run() {
        Task { @MainActor in
            let code = Launch.args.contains("--selftest-terminal") ? await checkTerminal() : await check()
            print(code == 0 ? "SELFTEST PASSED" : "SELFTEST FAILED")
            exit(code)
        }
    }

    private static func check() async -> Int32 {
        guard let i = Launch.args.firstIndex(of: "--selftest"), i + 1 < Launch.args.count else {
            print("usage: --selftest <folder> [profile]"); return 2
        }
        let folder = Launch.args[i + 1]
        let wanted = i + 2 < Launch.args.count ? Launch.args[i + 2] : nil
        guard let wd = Runner.toolchain.wd else { print("wd not found"); return 1 }
        let r = await Runner.run(wd, ["sessions", "--json"], env: Runner.baseEnv(path: Runner.toolchain.path), timeout: 30)
        let dec = JSONDecoder()
        dec.keyDecodingStrategy = .convertFromSnakeCase
        guard r.ok, let state = try? dec.decode(LocalState.self, from: Data(r.out.utf8)) else {
            print("cannot read wd sessions: \(r.text.prefix(200))"); return 1
        }
        // an explicit profile must exist: never fall back to another account
        let chosen: ProfileInfo? = wanted == nil ? state.profiles.first : state.profile(wanted!)
        guard let profile = chosen else { print("unknown profile: \(wanted ?? "-")"); return 2 }
        let probe = ".switchboard-selftest-\(UUID().uuidString.prefix(8)).txt"
        let probePath = (folder as NSString).appendingPathComponent(probe)
        guard !FileManager.default.fileExists(atPath: probePath) else { print("probe path exists"); return 1 }
        print("profile=\(profile.label) realm=\(profile.realm) folder=\(folder)")
        let chat = ChatSession(profile: profile, cwd: folder, title: "selftest")
        chat.start(name: "switchboard-selftest", permissionMode: "default")  // ask for every edit, so the prompt path is exercised
        chat.send("只回覆「OK」兩個字，不要使用任何工具。")
        guard await wait(chat, for: { $0.phase == .idle && $0.items.contains { $0.kind == .assistant } }) else {
            print("no reply; phase=\(chat.phase) items=\(chat.items.map(\.text))"); chat.close(); return 1
        }
        print("reply: \(chat.items.last { $0.kind == .assistant }?.text ?? "")  session=\(chat.sessionId ?? "-")")
        chat.send("用 Write 工具建立檔案 \(probe)，內容是 hi。")
        guard await wait(chat, for: { $0.phase == .needsPermission }) else {
            print("no permission request; phase=\(chat.phase)"); chat.close(); return 1
        }
        print("permission: \(chat.permission?.tool ?? "") — \(chat.permission?.summary ?? "")")
        if let pid = chat.permission?.id { chat.answer(id: pid, allow: false) }
        guard await wait(chat, for: { $0.phase == .idle }) else {
            print("did not settle after deny; phase=\(chat.phase)"); chat.close(); return 1
        }
        let created = FileManager.default.fileExists(atPath: probePath)
        if created { try? FileManager.default.removeItem(atPath: probePath) }
        print("after deny: file created=\(created); last reply: \(chat.items.last { $0.kind == .assistant }?.text.prefix(80) ?? "")")
        chat.close()
        return created ? 1 : 0
    }

    private static func checkTerminal() async -> Int32 {
        guard let sid = Launch.value("--selftest-terminal") else { print("usage: --selftest-terminal <sessionId>"); return 2 }
        guard let wd = Runner.toolchain.wd else { print("wd not found"); return 1 }
        let r = await Runner.run(wd, ["sessions", "--json"], env: Runner.baseEnv(path: Runner.toolchain.path), timeout: 30)
        let dec = JSONDecoder()
        dec.keyDecodingStrategy = .convertFromSnakeCase
        guard r.ok, let state = try? dec.decode(LocalState.self, from: Data(r.out.utf8)),
              let s = state.sessions.first(where: { $0.sessionId == sid }), let p = state.profile(s.profile) else {
            print("session not found: \(sid)"); return 1
        }
        let token = "sb-\(UUID().uuidString.prefix(6))"
        let text = "第一行：只回覆 \(token)\n第二行：不要使用任何工具"
        if case .failure(let e) = await Runner.sendToTerminal(sessionId: sid, pid: s.pid, profile: p, text: text) {
            print("send failed: \(e.localizedDescription)"); return 1
        }
        let end = Date().addingTimeInterval(90)
        while Date() < end {
            // a new session writes its transcript only once the first message arrives
            guard let url = await Transcript.locate(reported: s.transcript, configDir: p.configDir, sessionId: sid) else {
                try? await Task.sleep(nanoseconds: 1_000_000_000); continue
            }
            let items = Transcript.load(url)
            if items.contains(where: { $0.kind == .user && $0.text == text }) {
                let replied = items.contains { $0.kind == .assistant && $0.text.contains(token) }
                print("received as one message; replied=\(replied)")
                if replied { return await checkQueue(sid: sid, profile: p, wd: wd, url: url) }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        print("message or reply not found in transcript"); return 1
    }

    /// Queue: make the session busy, submit while it works, and expect the
    /// message to go out by itself once it's idle (snapshots drive the flush).
    private static func checkQueue(sid: String, profile p: ProfileInfo, wd: String, url: URL) async -> Int32 {
        func snapshot() async -> [Session] {
            let r = await Runner.run(wd, ["sessions", "--json"], env: Runner.baseEnv(path: Runner.toolchain.path), timeout: 30)
            let dec = JSONDecoder()
            dec.keyDecodingStrategy = .convertFromSnakeCase
            return (try? dec.decode(LocalState.self, from: Data(r.out.utf8)))?.sessions ?? []
        }
        let busyText = "請從 1 數到 40，每個數字一行，不要使用任何工具"
        var started = false
        for _ in 0..<30 where !started {  // the first reply may still be finishing
            guard let s = await snapshot().first(where: { $0.sessionId == sid }) else { print("session gone"); return 1 }
            if case .success = await Runner.sendToTerminal(sessionId: sid, pid: s.pid, profile: p, text: busyText) { started = true; break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard started else { print("could not start the busy turn"); return 1 }
        var busy: Session?
        for _ in 0..<20 {
            if let s = await snapshot().first(where: { $0.sessionId == sid }), s.status == "busy" { busy = s; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard let b = busy else { print("never saw it busy"); return 1 }
        let token = "sbq-\(UUID().uuidString.prefix(6))"
        let text = "只回覆 \(token)"
        let outbox = TerminalOutbox.shared
        outbox.router = { _ in .local(p) }
        outbox.submit(text, to: b)
        guard outbox.queued[b.outboxKey] != nil else { print("not queued while busy"); return 1 }
        print("queued while busy")
        let end = Date().addingTimeInterval(180)
        while Date() < end {
            outbox.flush(await snapshot())
            let items = Transcript.load(url)
            if items.contains(where: { $0.kind == .assistant && $0.text.contains(token) }) {
                let after = items.firstIndex { $0.kind == .user && $0.text == text } ?? -1
                let counted = items.firstIndex { $0.kind == .user && $0.text == busyText } ?? Int.max
                print("queued message sent after the busy turn: \(after > counted)")
                return after > counted ? 0 : 1
            }
            if let n = outbox.notes[b.outboxKey], !n.ok { print("queue failed: \(n.text)"); return 1 }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        print("queued message not delivered"); return 1
    }

    private static func wait(_ c: ChatSession, timeout: TimeInterval = 120, for done: (ChatSession) -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if done(c) { return true }
            if case .ended = c.phase { return false }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }
}
