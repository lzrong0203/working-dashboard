import AppKit
import Foundation

/// `Switchboard --selftest <folder> [profile]`: runs the real chat engine once
/// without UI -- a reply, then a permission request that gets denied -- prints
/// what happened and exits (0 = passed). Used to check a build end to end.
@MainActor
enum SelfTest {
    static var requested: Bool { Launch.args.contains("--selftest") }

    static func run() {
        Task { @MainActor in
            let code = await check()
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
