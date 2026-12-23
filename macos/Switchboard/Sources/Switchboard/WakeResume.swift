import AppKit
import Foundation
import Network
import UserNotifications

/// 醒來接續: after the Mac wakes (the lid opened after a commute) or the
/// network comes back, a session on this machine whose last turn was cut off
/// by the sleep or the missing network -- and that nothing has happened to
/// since -- gets one short message typed into its Terminal tab, asking it to
/// carry on. Sessions that went on by themselves (a later notification, a peer
/// message, you) are left alone, so a turn is spent only where one was lost.
///
/// Why: a turn in flight when the lid closes ends with "went to sleep
/// mid-response"; while the lid is shut, Power Nap wakes the Mac for a moment
/// now and then, a scheduled wakeup or a background notification fires, and the
/// turn dies on "Can't reach the API server". Either way the session then sits
/// at its prompt until someone types "continue".
@MainActor
final class WakeResume {
    static let shared = WakeResume()
    static let enabledKey = "resumeAfterWake"
    var enabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }

    private weak var store: Store?
    /// when the current outage began (sleep, or the network going away); nil once the API answers again
    private var outageSince: Date?
    /// bumped by every sleep, outage, comeback and switch-off: a pending run of an older one stops
    private var generation = 0
    /// between willSleep and didWake
    private var asleep = false
    /// A cut-off conversation found but not resumed yet: the error line it was
    /// found at, the outage it belongs to (that outage's start), and how many
    /// messages you had submitted to it then.
    private struct Pin { let cut: Transcript.CutOff; let outage: Date; let revision: Int }
    /// By session id. Pinned as soon as it's seen (also while busy or at a
    /// question) and kept across outages until settled, so a new outage
    /// neither loses nor widens them. Within its outage a different last line
    /// means it moved on (you, a notification, its own retry).
    private var pending: [String: Pin] = [:]
    /// sessions (ids) dealt with in the current generation
    private var handled: Set<String> = []
    private let monitor = NWPathMonitor()
    private var pathUp = true
    private var started = false

    /// When the app missed the sleep (rare): errors this far back still count.
    private static let fallbackWindow: TimeInterval = 3 * 3600
    /// Looks after the API answers, as delays from the previous one: first give
    /// Claude Code's own retries, a pending notification or you a moment, then
    /// come back for sessions that were busy or at a question.
    private static let looks: [UInt64] = [20, 100, 180, 300]
    /// Errors count up to this long after the API answered again: a turn that
    /// was already retrying gives up only after Claude Code's ~3 minutes of retries.
    private static let lateErrors: TimeInterval = 240
    /// A pending conversation is forgotten once its error is this old.
    private static let pendingLimit: TimeInterval = 3 * 3600

    func start(store: Store) {
        guard !started else { return }
        started = true
        self.store = store
        let nc = NSWorkspace.shared.notificationCenter
        // delivered on the main queue: act at once, before the Mac goes to sleep
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.asleep = true
                self?.wentDown(why: "sleep")
            }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.asleep = false
                self?.cameBack(why: "wake")
            }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor in self?.pathChanged(up) }
        }
        monitor.start(queue: DispatchQueue(label: "switchboard.wake-resume.path"))
    }

    /// The gear-menu switch. Off: stop what's pending and forget the outage.
    func setEnabled(_ on: Bool) {
        guard !on else { return }
        generation += 1
        outageSince = nil
        pending = [:]
        handled = []
    }

    private func pathChanged(_ up: Bool) {
        guard up != pathUp else { return }
        pathUp = up
        if up { cameBack(why: "network") } else { wentDown(why: "network") }
    }

    private func wentDown(why: String) {
        generation += 1  // stop a run in progress: no typing into a Mac going to sleep
        guard enabled else { return }
        // a sleep is heard of at once; a network drop may reach the app a little
        // after Claude Code ran into it
        if outageSince == nil { outageSince = Date().addingTimeInterval(why == "network" ? -60 : 0) }
        Log.write("wake-resume: down (\(why))")
    }

    private func cameBack(why: String) {
        guard enabled else { outageSince = nil; return }
        let since: Date
        if let o = outageSince {
            since = o
        } else if why == "wake" {
            since = Date().addingTimeInterval(-Self.fallbackWindow)
        } else if !pending.isEmpty {
            since = Date()  // only the pending ones
        } else {
            return  // the network was never seen going away
        }
        generation += 1
        handled = []
        let gen = generation
        Log.write("wake-resume: back (\(why)), outage since \(Log.stamp(since))")
        Task { await run(gen: gen, since: since) }
    }

    private var current: (Int) -> Bool { { [weak self] gen in self.map { gen == $0.generation && $0.enabled && !$0.asleep } ?? false } }

    private func run(gen: Int, since: Date) async {
        // 1. wait until the API answers with the screen on (Wi-Fi takes a moment
        //    after the lid opens; a Power Nap wake keeps the screen off)
        while current(gen) {
            if Self.displayAwake, await Self.apiReachable() { break }
            try? await Task.sleep(nanoseconds: 10_000_000_000)
        }
        guard current(gen) else { return }
        outageSince = nil
        let until = Date().addingTimeInterval(Self.lateErrors)
        // 2. note what was cut off right away (a new outage soon after must not
        //    lose it), then look a few times and resume. One log line after the
        //    first look and one at the end, so a quiet night reads differently
        //    from a check that never ran.
        let first = await scan(gen: gen, since: since, until: until, deliver: false)
        guard current(gen) else { return }  // asleep again mid-look: the count would be partial
        if let first {
            Log.write("wake-resume: checked \(first.checked) sessions, \(pending.count) cut off"
                      + (first.twice > 0 ? ", \(first.twice) open in two places (left alone)" : ""))
        } else {
            Log.write("wake-resume: no session list yet, looking again shortly")
        }
        var resumed = 0, notSent = 0
        for delay in Self.looks {
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard current(gen) else { return }
            if let t = await scan(gen: gen, since: since, until: until, deliver: Self.displayAwake) {
                resumed += t.resumed
                notSent += t.failed
            }
        }
        guard current(gen) else { return }
        Log.write("wake-resume: done, resumed \(resumed), not sent \(notSent), still cut off \(pending.count)")
    }

    /// What one look found.
    private struct Tally { var checked = 0, twice = 0, resumed = 0, failed = 0 }

    private func scan(gen: Int, since: Date, until: Date, deliver: Bool) async -> Tally? {
        guard let store, let st = store.state else { return nil }
        let now = Date()
        // pins carried over from earlier outages are dropped once old
        pending = pending.filter { $0.value.outage == since || now.timeIntervalSince($0.value.cut.at) < Self.pendingLimit }
        // one conversation open in two tabs (or under two accounts sharing one
        // transcript store, or in a scratch or in-app copy): which one to type
        // into is unclear, leave it
        let counts = Dictionary(Self.localRows(st).map { ($0.sessionId, 1) }, uniquingKeysWith: +)
        var resumed: [String] = []
        var failed: [String] = []
        let targets = Self.targets(st, store)
        var tally = Tally()
        tally.twice = targets.filter { counts[$0.sessionId, default: 0] > 1 }.count
        for s in targets where counts[s.sessionId] == 1 {
            guard current(gen) else { break }
            let sid = s.sessionId
            guard !handled.contains(sid), let p = st.profile(s.profile) else { continue }
            let configDir = p.configDir
            let found = await Task.detached { () -> (URL, Transcript.End)? in
                guard let url = Transcript.onlyFile(configDir: configDir, sessionId: sid) else { return nil }
                return (url, Transcript.end(url))
            }.value
            guard current(gen), let (url, end) = found else { continue }
            tally.checked += 1
            switch end {
            case .unsure:
                continue  // look again next time, pin kept
            case .wentOn:
                // it moved on during this outage (you, a notification): leave it for this comeback
                if let pin = pending.removeValue(forKey: sid), pin.outage == since { handled.insert(sid) }
                continue
            case .cutOff(let last):
                if let pin = pending[sid], pin.cut != last {
                    pending[sid] = nil
                    if pin.outage == since {  // moved on within this outage and was cut off again: you were there
                        handled.insert(sid)
                        continue
                    }
                }
                if pending[sid] == nil {
                    // a session started after the line came back had no turn to lose
                    let started = s.startedAt > 0 ? Date(timeIntervalSince1970: Double(s.startedAt) / 1000) : .distantPast
                    guard last.at >= since, last.at <= until, started < until.addingTimeInterval(-Self.lateErrors) else { continue }
                    pending[sid] = Pin(cut: last, outage: since, revision: TerminalOutbox.shared.revision(s.outboxKey))
                    Log.write("wake-resume: cut off session=\(sid) (\(last.bySleep ? "sleep" : "network"))")
                }
            }
            guard deliver, s.acceptsInput, let pin = pending[sid] else { continue }
            switch await resume(s, pin: pin, url: url, configDir: configDir, gen: gen) {
            case .resumed:
                handled.insert(sid)
                pending[sid] = nil
                resumed.append(s.title)
            case .later:
                break
            case .wentOn:
                handled.insert(sid)
                pending[sid] = nil
            case .failed(let why):
                handled.insert(sid)
                pending[sid] = nil
                failed.append("\(s.title)：\(why)")
            case .stale:
                return nil  // an older run: its outcome says nothing about the current one
            }
        }
        notify(resumed: resumed, failed: failed)
        tally.resumed = resumed.count
        tally.failed = failed.count
        return tally
    }

    private enum Outcome { case resumed, later, wentOn, failed(String), stale }

    /// Why the last check before typing said no.
    private final class Attempt { var fingerprint: Transcript.Fingerprint?; var retry = false; var backgroundOnly = false }

    private func resume(_ s: Session, pin: Pin, url: URL, configDir: String, gen: Int) async -> Outcome {
        let sid = s.sessionId, pid = s.pid
        let attempt = Attempt()
        attempt.backgroundOnly = s.statusDetail == "background"  // wd: busy, but its turn is over
        let current = self.current
        let r = await TerminalOutbox.shared.sendNow(Self.message(pin.cut), to: s, note: "電腦醒來後，總機自動請它接續", revision: pin.revision,
            precheck: { tty in
                guard Self.displayAwake else { return Runner.TerminalSendError("螢幕沒亮。", retryLater: true) }
                let before = Transcript.fingerprint(url)
                switch Transcript.end(url) {
                case .unsure: return Runner.TerminalSendError("對話紀錄正在寫入。", retryLater: true)
                case .cutOff(let c) where c == pin.cut: break
                default: return CancellationError()  // it went on
                }
                // its input box is empty (a half-typed line of yours would go out with this)
                let screen = await Runner.visibleText(tty: tty)
                switch screen.flatMap(Self.inputBoxEmpty) {
                case true?: break
                case false?: return Runner.TerminalSendError("它的輸入框裡有字，沒有替你打。")
                case nil:
                    // no box on screen: a question or permission prompt may be up, look again later
                    let status = Runner.liveStatus(sessionId: sid, pid: pid, configDir: configDir)
                    if status != "idle" && status != "shell" { return Runner.TerminalSendError("它現在不在等輸入。", retryLater: true) }
                    return Runner.TerminalSendError("看不出它的輸入框是不是空的，沒有替你打。")
                }
                guard let fp = before, Transcript.fingerprint(url) == fp else {
                    return Runner.TerminalSendError("對話紀錄剛有變動。", retryLater: true)
                }
                attempt.fingerprint = fp
                return nil
            },
            proceed: { [weak self] in
                // right before typing: nothing written since the checks, still this
                // process's conversation and not at a question, the only tab with it
                guard let self, current(gen) else { return false }
                let status = Runner.liveStatus(sessionId: sid, pid: pid, configDir: configDir)
                // at its prompt: idle, a background command running, or (as checked a moment ago) only background agents left
                let ready = status == "idle" || status == "shell" || (status == "busy" && attempt.backgroundOnly)
                let alone = self.store?.state.map { Self.localRows($0).filter { $0.sessionId == sid }.map(\.pid) == [pid] } ?? false
                guard Self.displayAwake, Transcript.fingerprint(url) == attempt.fingerprint, ready, alone else {
                    attempt.retry = true
                    return false
                }
                return true
            })
        guard gen == generation else { return .stale }
        switch r {
        case .success:
            Log.write("wake-resume: resumed session=\(sid)")
            return .resumed
        case .failure(let e as Runner.TerminalSendError) where e.retryLater:
            Log.write("wake-resume: later session=\(sid)")
            return .later
        case .failure(is CancellationError):
            if attempt.retry || !current(gen) { Log.write("wake-resume: later session=\(sid)"); return .later }
            Log.write("wake-resume: not sent session=\(sid) (it went on)")
            return .wentOn
        case .failure(let e):
            Log.write("wake-resume: failed session=\(sid)")
            return .failed(e.localizedDescription)
        }
    }

    /// Every live row on this machine, scratch and in-app ones included (for telling duplicates).
    private static func localRows(_ st: LocalState) -> [Session] {
        st.sessions.filter { ($0.host.isEmpty || $0.host == st.host) && $0.pid > 0 && !$0.sessionId.isEmpty }
    }

    /// `--selftest-wake`: the real resume path (every check, then typing) for
    /// one session, as after a wake, with `store` holding a fresh snapshot.
    func selfTestResume(_ s: Session, store: Store, url: URL, cut: Transcript.CutOff, configDir: String) async -> String {
        self.store = store
        let pin = Pin(cut: cut, outage: .distantPast, revision: TerminalOutbox.shared.revision(s.outboxKey))
        switch await resume(s, pin: pin, url: url, configDir: configDir, gen: generation) {
        case .resumed: return "resumed"
        case .later: return "later"
        case .wentOn: return "went on"
        case .failed(let why): return "failed: \(why)"
        case .stale: return "stale"
        }
    }

    /// This machine's terminal sessions that could be resumed.
    private static func targets(_ st: LocalState, _ store: Store?) -> [Session] {
        (store?.externalSessions ?? []).filter { s in
            (s.host.isEmpty || s.host == st.host) && !s.isBackground && s.pid > 0 && !s.sessionId.isEmpty
        }
    }

    /// The dimmed hint Claude Code shows in an empty input box right after an
    /// API error (2.1.357). The screen text carries no dimming, so only hints
    /// known here count as empty; any other text counts as yours.
    static let emptyBoxHints: Set<String> = ["Send a message to try again"]

    /// Whether Claude Code's input box, as the tab shows it, is empty: the
    /// last box drawn between two full rules (from the first column, the same
    /// width), whose first line starts with its ❯ prompt. nil when no such box
    /// is on screen or the layout is unclear.
    static func inputBoxEmpty(_ screen: String) -> Bool? {
        let lines = screen.components(separatedBy: "\n").map { String($0.reversed().drop(while: { $0 == " " }).reversed()) }
        func isRule(_ l: String) -> Bool { l.count >= 10 && l.allSatisfy { $0 == "─" } }
        guard let bottom = lines.lastIndex(where: isRule),
              let top = lines[..<bottom].lastIndex(where: isRule), top + 1 < bottom,
              lines[top].count == lines[bottom].count else { return nil }
        let box = lines[(top + 1)..<bottom]
        guard let first = box.first, first.hasPrefix("❯") else { return nil }
        // an inner rule or prompt inside the box: not a layout this knows
        if box.dropFirst().contains(where: { $0.contains("────") || $0.trimmingCharacters(in: .whitespaces).hasPrefix("❯") }) { return nil }
        let rest = ([String(first.dropFirst())] + box.dropFirst()).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return rest.isEmpty || (rest.count == 1 && emptyBoxHints.contains(rest[0]))
    }

    /// What's typed in: fixed text (nothing from the transcript), short -- the
    /// cost of the turn is the session reading its own conversation again.
    static func message(_ cut: Transcript.CutOff) -> String {
        let what = cut.bySleep ? "電腦睡眠，你上一輪回應到一半就中斷了" : "剛剛斷網，你上一輪連不到 API、在半路中斷了"
        return """
        （總機自動送出）\(what)。\
        請先確認中斷前那一步有沒有完成，再從中斷的地方接著做，不要重做已經完成的事。\
        中斷期間可能漏掉背景工作的通知或排程喚醒；原本有 /loop、ScheduleWakeup 或 Monitor 的話，確認還在，需要就重新設定。
        """
    }

    private func notify(resumed: [String], failed: [String]) {
        guard !resumed.isEmpty || !failed.isEmpty, Bundle.main.bundleIdentifier != nil, !Launch.demo else { return }
        let c = UNMutableNotificationContent()
        c.title = resumed.isEmpty ? "醒來接續：有 session 沒接上" : "醒來接續了 \(resumed.count) 個 session"
        c.body = (resumed + failed.map { "沒送出：\($0)" }).joined(separator: "\n")
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "wake-resume-\(Date().timeIntervalSince1970)", content: c, trigger: nil))
    }

    private static var displayAwake: Bool { CGDisplayIsAsleep(CGMainDisplayID()) == 0 }

    /// The API host answers at all (any HTTP status). Nothing is sent but the request line.
    nonisolated static func apiReachable() async -> Bool {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/")!, cachePolicy: .reloadIgnoringLocalCacheData,
                             timeoutInterval: 6)
        req.httpMethod = "HEAD"
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return resp is HTTPURLResponse
    }
}
