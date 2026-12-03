import SwiftUI

/// Claude's markdown, drawn natively: headings, lists, quotes, fenced code and
/// tables as blocks; bold, italic, inline code and links within lines. With
/// `links: false` link targets are dropped, so text that came from another
/// machine can't open anything on this one.
struct MarkdownText: View {
    let text: String
    var links = true

    var body: some View {
        let blocks = MarkdownBlock.parse(text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { i in view(for: blocks[i]) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(for b: MarkdownBlock) -> some View {
        switch b {
        case .heading(let level, let s):
            Text(inline(s)).sbFont(level <= 1 ? .title2 : level == 2 ? .title3 : .headline, weight: .semibold)
                .padding(.top, 4)
        case .paragraph(let s):
            Text(inline(s))
        case .list(let items):
            VStack(alignment: .leading, spacing: 3) {
                ForEach(items.indices, id: \.self) { i in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(items[i].marker).foregroundStyle(.secondary).monospacedDigit()
                        Text(inline(items[i].text))
                    }
                    .padding(.leading, CGFloat(items[i].depth) * 16)
                }
            }
        case .quote(let s):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1).fill(Color.secondary.opacity(0.5)).frame(width: 3)
                Text(inline(s)).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(let s):
            CodeBlock(text: s)
        case .table(let rows):
            MarkdownTable(rows: rows, inline: inline)
        case .rule:
            Divider()
        }
    }

    private func inline(_ s: String) -> AttributedString {
        var a = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
        if !links {
            for run in a.runs where run.link != nil { a[run.range].link = nil }
        }
        return a
    }
}

private struct MarkdownTable: View {
    let rows: [[String]]
    let inline: (String) -> AttributedString

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                ForEach(rows.indices, id: \.self) { r in
                    GridRow {  // only the cells a row has: Grid handles ragged rows
                        ForEach(rows[r].indices, id: \.self) { c in
                            Text(inline(rows[r][c]))
                                .fontWeight(r == 0 ? .semibold : .regular)
                                .frame(maxWidth: 360, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if r == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                }
            }
            .padding(8)
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.07)))
    }
}

enum MarkdownBlock: Equatable {
    struct Item: Equatable { let depth: Int; let marker: String; let text: String }
    case heading(Int, String)
    case paragraph(String)
    case list([Item])
    case quote(String)
    case code(String)
    case table([[String]])
    case rule

    /// Line-based: good enough for chat replies, never throws, never drops text.
    static func parse(_ text: String) -> [MarkdownBlock] {
        var out: [MarkdownBlock] = []
        var para: [String] = [], items: [Item] = [], rows: [[String]] = [], quote: [String] = []
        var sawDelimiter = false
        func flush() {
            if !para.isEmpty { out.append(.paragraph(para.joined(separator: "\n"))); para = [] }
            if !items.isEmpty { out.append(.list(items)); items = [] }
            if !rows.isEmpty { out.append(.table(rows)); rows = []; sawDelimiter = false }
            if !quote.isEmpty { out.append(.quote(quote.joined(separator: "\n"))); quote = [] }
        }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if let fence = openingFence(t) {  // fenced code, to a closing fence at least as long (or the end)
                flush()
                var code: [String] = []
                i += 1
                while i < lines.count, !closes(lines[i], fence) { code.append(lines[i]); i += 1 }
                out.append(.code(code.joined(separator: "\n")))
                i += 1
                continue
            }
            defer { i += 1 }
            if t.isEmpty { flush(); continue }
            if let h = heading(t) { flush(); out.append(.heading(h.0, h.1)); continue }
            if t == "---" || t == "***" || t == "___" { flush(); out.append(.rule); continue }
            if t.hasPrefix("|") {
                if rows.isEmpty { flush() }
                // only the delimiter right under the header; a data row like "| - | - |" stays
                if !(rows.count == 1 && !sawDelimiter && isSeparatorRow(t)) { rows.append(cells(t)) } else { sawDelimiter = true }
                continue
            }
            if t.hasPrefix(">") {
                if quote.isEmpty { flush() }
                quote.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces))
                continue
            }
            if let item = listItem(line) {
                if items.isEmpty { flush() }
                items.append(item)
                continue
            }
            if !items.isEmpty, line.hasPrefix("  ") {  // a list item's continuation line
                let last = items.removeLast()
                items.append(Item(depth: last.depth, marker: last.marker, text: last.text + "\n" + t))
                continue
            }
            if !rows.isEmpty || !items.isEmpty || !quote.isEmpty { flush() }
            para.append(line)
        }
        flush()
        return out
    }

    /// "```swift" -> ("`", 3); also ~~~. nil if the line doesn't open a fence.
    private static func openingFence(_ t: String) -> (Character, Int)? {
        guard let c = t.first, c == "`" || c == "~" else { return nil }
        let n = t.prefix { $0 == c }.count
        // "```code``` more" is inline code, not a fence: a backtick fence's info string has no backtick
        if c == "`", t.dropFirst(n).contains("`") { return nil }
        return n >= 3 ? (c, n) : nil
    }

    private static func closes(_ line: String, _ fence: (Character, Int)) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        let n = t.prefix { $0 == fence.0 }.count
        return n >= fence.1 && t.dropFirst(n).allSatisfy(\.isWhitespace)
    }

    private static func heading(_ t: String) -> (Int, String)? {
        let hashes = t.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), t.dropFirst(hashes).first == " " else { return nil }
        return (hashes, t.dropFirst(hashes).trimmingCharacters(in: .whitespaces))
    }

    private static func listItem(_ line: String) -> Item? {
        let indent = line.prefix { $0 == " " }.count
        let t = line.dropFirst(indent)
        if let f = t.first, "-*+•".contains(f), t.dropFirst().first == " " {
            return Item(depth: indent / 2, marker: "•", text: String(t.dropFirst(2)))
        }
        let digits = t.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3 {
            let rest = t.dropFirst(digits.count)
            if let p = rest.first, p == "." || p == ")", rest.dropFirst().first == " " {
                return Item(depth: indent / 2, marker: "\(digits).", text: String(rest.dropFirst(2)))
            }
        }
        return nil
    }

    private static func isSeparatorRow(_ t: String) -> Bool {
        t.contains("-") && t.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ t: String) -> [String] {
        var s = Substring(t)
        if s.hasPrefix("|") { s = s.dropFirst() }
        if s.hasSuffix("|") { s = s.dropLast() }
        return s.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
