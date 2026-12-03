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
        label.onAppear {
            // --open <window>: the menu-bar label is the first view that exists,
            // so open the requested window from here (once)
            guard !Self.openedAtLaunch else { return }
            Self.openedAtLaunch = true
            for id in ["main", "dispatch", "board"] where Launch.opens(id) {
                activateApp()
                openWindow(id: id)
            }
        }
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
