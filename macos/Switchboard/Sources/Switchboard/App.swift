import AppKit
import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let store = Store()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // writing to a child that just exited must not kill the app
        signal(SIGPIPE, SIG_IGN)
        if SelfTest.requested { SelfTest.run(); return }
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }
        store.start()
    }

    /// Every quit route (Dock, app menu, ⌘Q, the gear menu) asks before stopping open chats.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let live = store.chats.filter(\.isAlive)
        guard !live.isEmpty, !SelfTest.requested else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "結束總機？"
        a.informativeText = "總機裡還有 \(live.count) 段對話開著。結束後它們會停下來，對話內容會保留，之後可以再接手。"
        a.addButton(withTitle: "結束")
        a.addButton(withTitle: "取消")
        activateApp()
        return a.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    // clicking the Dock icon with no window open brings the main window back
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { NotificationCenter.default.post(name: .openMainWindow, object: nil) }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.chats.forEach { $0.closeNow() }
    }

    // show alerts even while one of our windows is in front
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

@main
struct SwitchboardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuView().environmentObject(delegate.store)
        } label: {
            MenuLabel().environmentObject(delegate.store)
        }
        .menuBarExtraStyle(.window)

        Window("總機", id: "main") {
            MainWindow().environmentObject(delegate.store)
        }
        .commands {
            CommandGroup(after: .toolbar) {
                Button("放大字體") { delegate.store.zoom(1) }.keyboardShortcut("+", modifiers: .command)
                Button("放大字體 ") { delegate.store.zoom(1) }.keyboardShortcut("=", modifiers: .command)
                Button("縮小字體") { delegate.store.zoom(-1) }.keyboardShortcut("-", modifiers: .command)
                Button("實際大小") { delegate.store.zoom(0) }.keyboardShortcut("0", modifiers: .command)
                Divider()
            }
            CommandGroup(replacing: .newItem) {
                Button("派新工作…") { NotificationCenter.default.post(name: .openDispatch, object: nil) }.keyboardShortcut("n")
            }
            CommandMenu("前往") {
                Button("上一個 session") { delegate.store.selectAdjacent(-1) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("下一個 session") { delegate.store.selectAdjacent(1) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Divider()
                Button("下一個需要你的") { delegate.store.selectNextNeedingYou() }.keyboardShortcut("j")
            }
        }
        .defaultSize(width: 1100, height: 720)
        .defaultLaunchBehavior(Launch.opens("main") ? .presented : .suppressed)

        Window("派新工作", id: "dispatch") {
            DispatchView().environmentObject(delegate.store)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(Launch.opens("dispatch") ? .presented : .suppressed)

        Window("看板", id: "board") {
            BoardView().environmentObject(delegate.store)
        }
        .defaultLaunchBehavior(Launch.opens("board") ? .presented : .suppressed)
    }
}

struct MenuLabel: View {
    @EnvironmentObject var store: Store
    @Environment(\.openWindow) private var openWindow
    private static var openedAtLaunch = false

    var body: some View {
        label
            .onAppear {
                // the menu-bar label is the first view that exists, so window
                // requests at launch (--open, "show main window") start here
                guard !Self.openedAtLaunch else { return }
                Self.openedAtLaunch = true
                let asked = ["main", "dispatch", "board"].filter { Launch.opens($0) }
                for id in asked { activateApp(); openWindow(id: id) }
                if asked.isEmpty && store.openMainAtLaunch && !SelfTest.requested { openWindow(id: "main") }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openMainWindow)) { _ in activateApp(); openWindow(id: "main") }
            .onReceive(NotificationCenter.default.publisher(for: .openDispatch)) { _ in activateApp(); openWindow(id: "dispatch") }
    }

    @ViewBuilder private var label: some View {
        let n = store.waitingCount
        if n > 0 {
            HStack(spacing: 2) {
                Image(systemName: "person.2.wave.2.fill")
                Text("\(n)")
            }
            .accessibilityLabel("總機，\(n) 個在等你")
        } else {
            Image(systemName: "person.2.wave.2").accessibilityLabel("總機")
        }
    }
}

extension Notification.Name {
    static let openMainWindow = Notification.Name("switchboard.openMainWindow")
    static let openDispatch = Notification.Name("switchboard.openDispatch")
}
