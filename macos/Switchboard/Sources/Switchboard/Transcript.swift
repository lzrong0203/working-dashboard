import Foundation

/// One row of a conversation, parsed from a transcript line or a stream-json event
/// (both use the same message shape).
struct ChatItem: Identifiable, Hashable {
    enum Kind: Hashable { case user, assistant, toolUse, toolResult, notice, error }
    var id: String
    var kind: Kind
    var text: String
    var tool: String = ""
    var detail: String = ""
    var isError = false
}

enum Transcript {
    /// Where a conversation's transcript lives: <config dir>/projects/<slug>/<id>.jsonl.
    static func file(configDir: String, sessionId: String) -> URL? {
        // projects/ is often a symlink (profiles sharing one transcript store): follow it
        let projects = URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath).appendingPathComponent("projects")
            .resolvingSymlinksInPath()
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return nil }
        for d in dirs {
            let f = d.appendingPathComponent("\(sessionId).jsonl")
            if FileManager.default.fileExists(atPath: f.path) { return f }
        }
        return nil
    }

    /// The end of a transcript, parsed (older history is skipped). Reads a file,
    /// so call it off the main thread.
    static func load(_ url: URL, maxBytes: UInt64 = TranscriptTail.initialBytes) -> [ChatItem] {
        let tail = TranscriptTail.Reader(url: url, initialBytes: maxBytes)
        return tail.refresh() ?? []
    }

    /// Finds a session's transcript off the main thread: the path wd reported
    /// while it still exists, otherwise a lookup under the account's projects/.
    static func locate(reported: String, configDir: String?, sessionId: String) async -> URL? {
        await Task.detached {
            if !reported.isEmpty, FileManager.default.fileExists(atPath: reported) { return URL(fileURLWithPath: reported) }
            return configDir.flatMap { file(configDir: $0, sessionId: sessionId) }
        }.value
    }

    /// The session's transcript in its account's projects/, only when there is
    /// exactly one candidate (an old copy must never speak for the live session).
    static func onlyFile(configDir: String, sessionId: String) -> URL? {
        let projects = URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath).appendingPathComponent("projects")
            .resolvingSymlinksInPath()
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return nil }
        let hits = Set(dirs.map { $0.appendingPathComponent("\(sessionId).jsonl") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map { $0.resolvingSymlinksInPath().path })
        return hits.count == 1 ? hits.first.map { URL(fileURLWithPath: $0) } : nil
    }

    /// True when the session's last turn is over and only background agents are
    /// left (Claude Code keeps the status at busy then, though its prompt takes
    /// input). Same rule and window as wd's `turn_ended`. A record still being
    /// written counts as "not over". Reads the file's end: call it off the main thread.
    static func turnEnded(_ url: URL) -> Bool {
        let window: UInt64 = 8 * 1024 * 1024
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let start = size > window ? size - window : 0
        try? h.seek(toOffset: start)
        // exactly the measured window, even if the file grows meanwhile (as wd reads it)
        guard let data = try? h.read(upToCount: Int(size - start)) ?? Data() else { return false }
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        guard let last = lines.popLast() else { return false }
        if last.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) { return false }  // being appended
        if start > 0, !lines.isEmpty { lines.removeFirst() }  // the window's partial first line
        for line in lines.reversed() {
            if let m = turnMarker(Data(line)) { return m }
        }
        return false
    }

    /// true: an end-of-turn record with background agents or a workflow still
    /// running; false: a main-thread message (a turn is under way), or a
    /// candidate line that can't be parsed (play safe); nil: says nothing
    /// (bookkeeping, sidechain, an end record with nothing in the background --
    /// Claude Code also writes those late, after the next turn started).
    static func turnMarker(_ line: Data) -> Bool? {
        func has(_ s: String) -> Bool { line.range(of: Data(s.utf8)) != nil }
        guard has("\"turn_duration\"") || has("\"user\"") || has("\"assistant\"") else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
        if let side = obj["isSidechain"] as? NSNumber, side.boolValue { return nil }
        let type = obj["type"] as? String
        if type == "system", obj["subtype"] as? String == "turn_duration" {
            // a JSON count, not true/false (Foundation bridges 1 and true alike: check the CF type)
            func count(_ k: String) -> Int {
                guard let n = obj[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return 0 }
                return n.intValue
            }
            return count("pendingBackgroundAgentCount") > 0 || count("pendingWorkflowCount") > 0 ? true : nil
        }
        return type == "user" || type == "assistant" ? false : nil
    }

    /// What Claude Code writes when a turn dies because the Mac slept or the
    /// network went away (its "API Error: ..." texts, 2.1.3xx). Errors with an
    /// HTTP status (400s, 429, 5xx) or about limits and safeguards are not a
    /// sleep's doing, whatever else they mention.
    static let sleepOrNetworkErrors = [
        "went to sleep mid-response", "Can't reach the API server", "Connection dropped", "Connection refused",
        "Connection error", "The response stopped arriving", "No response from API",
        "ENOTFOUND", "ECONNRESET", "ECONNREFUSED", "ETIMEDOUT", "EAI_AGAIN", "ENETUNREACH", "EHOSTUNREACH",
        "fetch failed", "socket hang up",
    ]

    static func isSleepOrNetworkError(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("API Error:") else { return false }
        if t.range(of: #"^API Error:\s*(HTTP\s*)?[1-5][0-9]{2}\b"#, options: [.regularExpression, .caseInsensitive]) != nil { return false }
        return sleepOrNetworkErrors.contains { t.contains($0) }
    }

    /// A conversation's last message when it is an API error of the sleep or
    /// network kind (see `cutOff`). `uuid` names that exact line (never empty).
    struct CutOff: Equatable {
        let uuid: String
        let text: String
        let at: Date
        var bySleep: Bool { text.contains("went to sleep") }
    }

    /// Where a conversation stands at its end: cut off (its last message is an
    /// API error of the sleep or network kind, with nothing after it), went on
    /// (anything else is last: a reply, a tool result, a message from you, a
    /// notification or another session), or can't be told right now (the file
    /// is being appended to or changed while it was read, or a candidate line
    /// can't be parsed) -- look again later.
    enum End: Equatable { case cutOff(CutOff), wentOn, unsure }

    /// The conversation's end (see `End`). Subagent lines don't count. Reads
    /// the file's end (usually the last 256 KB): call it off the main thread,
    /// or on it only for one file.
    static func end(_ url: URL) -> End {
        let windows: [UInt64] = [256 * 1024, 8 * 1024 * 1024]
        for window in windows {
            switch lastMessage(url, window: window) {
            case .unsure: return .unsure
            case .noMessage(let wholeFile): if wholeFile { return .wentOn }  // else: look further back
            case .message(let obj):
                guard obj["type"] as? String == "assistant", (obj["isApiErrorMessage"] as? NSNumber)?.boolValue == true,
                      let uuid = obj["uuid"] as? String, !uuid.isEmpty,
                      let ts = obj["timestamp"] as? String, let t = isoDate(ts) else { return .wentOn }
                let msg = obj["message"] as? [String: Any]
                var text = msg?["content"] as? String ?? ""
                if let parts = msg?["content"] as? [[String: Any]] {
                    text = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: " ")
                }
                return isSleepOrNetworkError(text) ? .cutOff(CutOff(uuid: uuid, text: text, at: t)) : .wentOn
            }
        }
        return .unsure
    }

    /// The cut-off line, if `end` says it was cut off.
    static func cutOff(_ url: URL) -> CutOff? {
        if case .cutOff(let c) = end(url) { return c }
        return nil
    }

    /// The file as it is now (device, inode, size): a change means something was written.
    struct Fingerprint: Equatable { let dev: Int64; let ino: UInt64; let size: Int64 }
    static func fingerprint(_ url: URL) -> Fingerprint? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return Fingerprint(dev: Int64(st.st_dev), ino: UInt64(st.st_ino), size: Int64(st.st_size))
    }

    private enum LastMessage { case message([String: Any]), noMessage(wholeFile: Bool), unsure }

    /// The newest main-thread user or assistant line within the file's last
    /// `window` bytes. `unsure` when the file is being appended to, changed
    /// before the answer was settled, or a candidate line doesn't parse.
    private static func lastMessage(_ url: URL, window: UInt64) -> LastMessage {
        guard let h = try? FileHandle(forReadingFrom: url) else { return .unsure }
        defer { try? h.close() }
        var before = stat()
        guard fstat(h.fileDescriptor, &before) == 0 else { return .unsure }
        let size = UInt64(before.st_size)
        let start = size > window ? size - window : 0
        guard (try? h.seek(toOffset: start)) != nil,
              let data = try? h.read(upToCount: Int(size - start)) ?? Data(), UInt64(data.count) == size - start else { return .unsure }
        let answer = newestMessage(in: data, partialFirst: start > 0)
        // the same file, the same length, now that the answer is settled: nothing was added meanwhile
        var after = stat()
        guard stat(url.path, &after) == 0, after.st_ino == before.st_ino, after.st_dev == before.st_dev,
              UInt64(after.st_size) == size else { return .unsure }
        if case .noMessage = answer { return .noMessage(wholeFile: start == 0) }
        return answer
    }

    private static func newestMessage(in data: Data, partialFirst: Bool) -> LastMessage {
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        guard let last = lines.popLast() else { return .noMessage(wholeFile: false) }
        if last.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) { return .unsure }  // being appended
        if partialFirst, !lines.isEmpty { lines.removeFirst() }  // the window's partial first line
        for line in lines.reversed() {
            let d = Data(line)
            guard messageTags.contains(where: { d.range(of: $0) != nil }) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return .unsure }
            if let side = obj["isSidechain"] as? NSNumber, side.boolValue { continue }
            let type = obj["type"] as? String
            if type == "user" || type == "assistant" { return .message(obj) }
        }
        return .noMessage(wholeFile: false)
    }

    /// A transcript timestamp ("2026-12-22T09:26:38.123Z"), with or without fractions.
    static func isoDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// Every message line has one of these as a value (its type and its role),
    /// however the JSON is spaced; `parse` checks the real type.
    private static let messageTags = [Data("\"user\"".utf8), Data("\"assistant\"".utf8)]

    /// Rows from complete transcript lines. Lines that can't be a message are
    /// skipped before JSON parsing (most of a transcript's bytes are tool output
    /// and bookkeeping).
    static func parseLines(_ chunk: Data, dropFirst: Bool, lineNo: inout Int) -> [ChatItem] {
        var lines = chunk.split(separator: 0x0A, omittingEmptySubsequences: true)
        if dropFirst, !lines.isEmpty { lines.removeFirst() }  // partial first line
        var items: [ChatItem] = []
        for line in lines {
            lineNo += 1
            guard messageTags.contains(where: { line.range(of: $0) != nil }),
                  let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            items += parse(obj, fallbackId: "t\(lineNo)")
        }
        return items
    }

    /// Message events to rows. Meta lines, slash-command echoes and thinking are skipped.
    static func parse(_ obj: [String: Any], fallbackId: String) -> [ChatItem] {
        let type = obj["type"] as? String ?? ""
        guard type == "user" || type == "assistant", obj["isMeta"] as? Bool != true,
              let msg = obj["message"] as? [String: Any] else { return [] }
        let base = obj["uuid"] as? String ?? fallbackId
        if let s = msg["content"] as? String {
            guard type == "user" else { return [ChatItem(id: base, kind: .assistant, text: s)] }
            if let n = injectedNotice(s) { return [ChatItem(id: base, kind: .notice, text: n)] }
            return isNoise(s) ? [] : [ChatItem(id: base, kind: .user, text: s)]
        }
        guard let blocks = msg["content"] as? [[String: Any]] else { return [] }
        var out: [ChatItem] = []
        for (i, b) in blocks.enumerated() {
            let id = "\(base)-\(i)"
            switch b["type"] as? String {
            case "text":
                let t = (b["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if type == "user", let n = injectedNotice(t) { out.append(ChatItem(id: id, kind: .notice, text: n)); continue }
                if t.isEmpty || (type == "user" && isNoise(t)) { continue }
                out.append(ChatItem(id: id, kind: type == "user" ? .user : .assistant, text: t))
            case "tool_use":
                let name = b["name"] as? String ?? "tool"
                let input = b["input"] as? [String: Any] ?? [:]
                out.append(ChatItem(id: b["id"] as? String ?? id, kind: .toolUse, text: toolSummary(name, input), tool: name,
                                    detail: compactJSON(input)))
            case "tool_result":
                let text = resultText(b["content"])
                out.append(ChatItem(id: id, kind: .toolResult, text: String(text.prefix(4000)),
                                    tool: b["tool_use_id"] as? String ?? "", isError: b["is_error"] as? Bool ?? false))
            default:
                continue  // thinking, images, ...
            }
        }
        return out
    }

    /// Messages Claude Code injects into the user turn (not typed by you).
    static func injectedNotice(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("<task-notification>") { return "（背景工作有結果了）" }
        if t.hasPrefix("<agent-message") || t.hasPrefix("<cross-session") { return "（其他 session 傳來訊息）" }
        return nil
    }

    static func isNoise(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("<command-") || t.hasPrefix("<local-command") || t.hasPrefix("<system-reminder>")
            || t.hasPrefix("Caveat: The messages below") || t.isEmpty
    }

    /// One readable line per tool call: the command, file, pattern or URL it acts on.
    static func toolSummary(_ name: String, _ input: [String: Any]) -> String {
        func s(_ k: String) -> String? { (input[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let short: (String) -> String = { p in
            let home = NSHomeDirectory()
            return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
        }
        switch name {
        case "Bash": return s("description") ?? s("command") ?? "執行指令"
        case "Read": return "讀取 " + short(s("file_path") ?? "")
        case "Write": return "寫入 " + short(s("file_path") ?? "")
        case "Edit", "MultiEdit": return "修改 " + short(s("file_path") ?? "")
        case "Grep": return "搜尋 \(s("pattern") ?? "")"
        case "Glob": return "找檔案 \(s("pattern") ?? "")"
        case "WebFetch": return "讀網頁 \(s("url") ?? "")"
        case "WebSearch": return "搜尋網路 \(s("query") ?? "")"
        case "Agent", "Task": return "交給子代理：\(s("description") ?? "")"
        default: return s("description") ?? s("command") ?? s("file_path") ?? name
        }
    }

    static func resultText(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let arr = content as? [[String: Any]] {
            return arr.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        }
        return ""
    }

    /// JSON for display; `limit` nil keeps everything (permission requests must
    /// be inspectable in full before approval).
    static func compactJSON(_ obj: Any, limit: Int? = 4000) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "" }
        let s = String(decoding: d, as: UTF8.self)
        return limit.map { String(s.prefix($0)) } ?? s
    }
}

/// Follows one transcript file without blocking the UI: the first read takes
/// the last `initialBytes`, later reads only what was appended since. At most
/// `maxItems` rows are kept.
actor TranscriptTail {
    static let initialBytes: UInt64 = 4_000_000
    static let maxItems = 500

    let url: URL
    private let reader: Reader

    init(url: URL) {
        self.url = url
        reader = Reader(url: url, initialBytes: Self.initialBytes)
    }

    /// All rows when the file changed since the last call, nil when it didn't.
    func refresh() -> [ChatItem]? { reader.refresh() }

    /// The synchronous part, also used by `Transcript.load`.
    final class Reader: @unchecked Sendable {
        let url: URL
        let initialBytes: UInt64
        private var offset: UInt64 = 0
        private var fileId: UInt64?
        private var started = false
        private var lineNo = 0
        private var items: [ChatItem] = []

        init(url: URL, initialBytes: UInt64) {
            self.url = url
            self.initialBytes = initialBytes
        }

        func refresh() -> [ChatItem]? {
            guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? h.close() }
            let size = (try? h.seekToEnd()) ?? 0
            var st = stat()
            let id: UInt64? = fstat(h.fileDescriptor, &st) == 0 ? UInt64(st.st_ino) : nil  // the file we opened
            if started && size == offset && id == fileId { return nil }
            var dropFirst = false
            var reset = false
            // first read, the file was rewritten or replaced, or so much was added
            // since last time that only the end matters
            if !started || size < offset || id != fileId || size - offset > initialBytes {
                fileId = id
                items = []
                offset = size > initialBytes ? size - initialBytes : 0
                dropFirst = offset > 0
                started = true
                reset = true
            }
            try? h.seek(toOffset: offset)
            let data = (try? h.readToEnd()) ?? Data()
            // complete lines only: a line still being written is read next time
            guard let nl = data.lastIndex(of: 0x0A) else { return reset ? items : nil }
            let chunk = data[data.startIndex...nl]
            offset += UInt64(chunk.count)
            items += Transcript.parseLines(Data(chunk), dropFirst: dropFirst, lineNo: &lineNo)
            if items.count > TranscriptTail.maxItems { items.removeFirst(items.count - TranscriptTail.maxItems) }
            return items
        }
    }
}
