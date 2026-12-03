import Foundation

/// Launch flags. `--demo` shows built-in sample data and runs nothing (for
/// screenshots and for trying the app without wd); `--open main|dispatch|board`
/// opens that window at launch; `--select <tag>` selects a row in the main window.
enum Launch {
    static let args = ProcessInfo.processInfo.arguments
    static let demo = args.contains("--demo")

    static func opens(_ id: String) -> Bool { value("--open") == id }

    /// The argument after `flag`, if given (e.g. `--select conv:<profile|sessionId>`).
    static func value(_ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

enum Demo {
    static let root = "/Users/you/Projects"

    static var state: LocalState {
        LocalState(
            host: "my-mac",
            profiles: [
                ProfileInfo(label: "personal", realm: "personal", configDir: "~/.claude", launchConfigDir: nil,
                            trustedDirs: ["\(root)/notes", "\(root)/blog", "\(root)/app"]),
                ProfileInfo(label: "side", realm: "personal", configDir: "~/.claude-side", launchConfigDir: "~/.claude-side",
                            trustedDirs: ["\(root)/videos"]),
                ProfileInfo(label: "work", realm: "work", configDir: "~/.claude-work", launchConfigDir: "~/.claude-work",
                            trustedDirs: ["\(root)/service"]),
            ],
            views: ["personal": 8740, "work": 8741],
            realmLabels: ["personal": "個人", "work": "公司"],
            sessions: [
                Session(profile: "personal", realm: "personal", sessionId: "d1", name: "整理讀書筆記", status: "waiting",
                        statusDetail: "permission prompt", minutesAgo: 2, cwd: "\(root)/notes", bridge: "session_demo1"),
                Session(profile: "personal", realm: "personal", sessionId: "d2", name: "部落格改版", kind: "bg", status: "busy",
                        minutesAgo: 6, cwd: "\(root)/blog", bridge: "session_demo2",
                        recap: "首頁改成卡片版面了，正在跑測試。"),
                Session(profile: "personal", realm: "personal", sessionId: "d3", name: "", status: "idle", minutesAgo: 40,
                        cwd: "\(root)/app", bridge: "session_demo3", recap: "登入頁的錯誤修好了，等你決定要不要發版。"),
                Session(profile: "side", realm: "personal", sessionId: "d4", name: "影片腳本", kind: "bg", status: "idle",
                        minutesAgo: 15, cwd: "\(root)/videos", recap: "三支腳本的初稿寫好了，放在 drafts/。"),
                Session(profile: "work", realm: "work", sessionId: "d5", name: "服務健康檢查", status: "busy", minutesAgo: 3,
                        cwd: "\(root)/service", bridge: "session_demo5", recap: "正在比對昨天和今天的錯誤率。"),
            ])
    }

    @MainActor static func chat(_ profile: ProfileInfo) -> ChatSession {
        let items = [
            ChatItem(id: "1", kind: .user, text: "幫我把 README 的安裝步驟補完整，跑過測試再跟我說結果"),
            ChatItem(id: "2", kind: .assistant, text: "好。我先看現在的 README 和測試設定。"),
            ChatItem(id: "3", kind: .toolUse, text: "讀取 ~/Projects/app/README.md", tool: "Read", detail: "{\"file_path\":\"README.md\"}"),
            ChatItem(id: "4", kind: .toolResult, text: "# app\n\n## Install\n(TODO)", tool: "3"),
            ChatItem(id: "5", kind: .toolUse, text: "Run the test suite", tool: "Bash", detail: "{\"command\":\"npm test\"}"),
            ChatItem(id: "6", kind: .toolResult, text: "42 passing (3s)", tool: "5"),
            ChatItem(id: "7", kind: .assistant, text: "測試 **42 個全過**。安裝步驟缺了 Node 版本和環境變數兩段，我寫好了，接下來要更新 `README.md`。"),
        ]
        let c = ChatSession(profile: profile, cwd: "\(root)/app", title: "README 安裝步驟", history: items, sessionId: "demo-chat")
        c.seedForDemo(permission: .init(id: "p1", tool: "Edit", summary: "修改 ~/Projects/app/README.md（新增「安裝」一節）",
                                        detail: "{\"file_path\":\"README.md\",\"old_string\":\"(TODO)\",\"new_string\":\"1. 安裝 Node 20 …\"}",
                                        input: [:], suggestions: nil),
                      phase: .needsPermission)
        return c
    }

    static var remote: [Session] {
        var s = Session(profile: "work", realm: "work", sessionId: "r1", name: "夜間資料整理", status: "busy", minutesAgo: 12,
                        cwd: "/home/you/pipeline", recap: "第 3 批資料處理完，正在比對欄位。")
        s.host = "work-mini"
        s.lastPrompt = "把昨天的資料重新跑一次，有錯誤就停下來"
        var h = Session(profile: "personal", realm: "personal", sessionId: "r2", name: "相簿備份", status: "idle", minutesAgo: 50,
                        cwd: "/home/you/photos", recap: "這週新增的 312 張照片都備份好了。")
        h.host = "home-server"
        return [s, h]
    }

    /// Transcript shown for the sample terminal session.
    static func transcript(for s: Session) -> [ChatItem] {
        guard s.sessionId == "d3" else { return [] }
        return [
            ChatItem(id: "x1", kind: .user, text: "登入頁按了沒反應，幫我查一下"),
            ChatItem(id: "x2", kind: .toolUse, text: "搜尋 onSubmit", tool: "Grep", detail: "{\"pattern\":\"onSubmit\"}"),
            ChatItem(id: "x3", kind: .toolResult, text: "src/login.tsx:42", tool: "x2"),
            ChatItem(id: "x4", kind: .toolUse, text: "修改 ~/Projects/app/src/login.tsx", tool: "Edit", detail: "{\"file_path\":\"src/login.tsx\"}"),
            ChatItem(id: "x5", kind: .toolResult, text: "ok", tool: "x4"),
            ChatItem(id: "x6", kind: .toolUse, text: "Run the test suite", tool: "Bash", detail: "{\"command\":\"npm test\"}"),
            ChatItem(id: "x7", kind: .toolResult, text: "43 passing (3s)", tool: "x6"),
            ChatItem(id: "x8", kind: .assistant, text: """
            ## 修好了

            按鈕的 `onSubmit` 少了 `preventDefault()`，表單送出後整頁重新載入，所以看起來沒反應。

            - 改了 `src/login.tsx` 一行
            - 測試 **43 個全過**

            | 檢查 | 結果 |
            |---|---|
            | 單元測試 | 43 / 43 |
            | 手動登入 | 正常 |

            要不要順便發版？
            """),
        ]
    }

    static var parked: [ParkedSession] {
        [ParkedSession(profile: "personal", realm: "personal", sessionId: "d6", name: "清理舊照片", cwd: "\(root)/notes",
                       stoppedAt: Date().addingTimeInterval(-3 * 3600))]
    }
}
