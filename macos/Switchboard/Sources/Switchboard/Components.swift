import AppKit
import SwiftUI

/// Bring our windows to the front: a menu-bar-only app is never active by itself.
@MainActor func activateApp() { NSApp.activate(ignoringOtherApps: true) }

// MARK: realms

/// One colour per realm, always shown together with the realm's name (never colour alone).
func realmColor(_ realm: String) -> Color {
    switch realm {
    case "personal": return .blue
    case "work": return .purple
    default:
        let palette: [Color] = [.teal, .pink, .brown, .indigo, .mint]
        return palette[realm.unicodeScalars.reduce(0) { $0 + Int($1.value) } % palette.count]
    }
}

/// A shape per realm too, so realms stay distinct without colour.
func realmSymbol(_ realm: String) -> String {
    switch realm {
    case "personal": return "house.fill"
    case "work": return "building.2.fill"
    default: return "circle.hexagongrid.fill"
    }
}

struct RealmBadge: View {
    let realm: String
    let label: String
    var compact = false

    var body: some View {
        Label(label, systemImage: realmSymbol(realm))
            .labelStyle(.titleAndIcon)
            .font(compact ? .caption2.bold() : .caption.bold())
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 5 : 7)
            .padding(.vertical, compact ? 1 : 2)
            .background(Capsule().fill(realmColor(realm)))
            .accessibilityLabel("\(label)帳號")
    }
}

// MARK: status

struct StatusGlyph: View {
    let status: String

    var body: some View {
        Image(systemName: symbol)
            .foregroundStyle(color)
            .font(.system(size: 12, weight: .semibold))
            .frame(width: 16)
            .accessibilityLabel(label)
    }

    private var symbol: String {
        switch status {
        case "waiting", "needsPermission": return "exclamationmark.circle.fill"
        case "busy", "working", "starting": return "circle.dotted.circle.fill"
        case "unread": return "circle.inset.filled"
        case "idle": return "circle.fill"
        case "stopped", "ended": return "stop.circle"
        default: return "circle"
        }
    }

    private var color: Color {
        switch status {
        case "waiting", "needsPermission": return .orange
        case "busy", "working", "starting": return .green
        case "unread": return .blue
        case "idle": return .gray.opacity(0.6)
        default: return .secondary
        }
    }

    private var label: String {
        switch status {
        case "waiting", "needsPermission": return "等你"
        case "busy", "working", "starting": return "工作中"
        case "unread": return "有新回覆"
        case "idle": return "閒置"
        case "stopped", "ended": return "已停止"
        default: return status
        }
    }
}

extension ChatSession.Phase {
    var key: String {
        switch self {
        case .starting: return "starting"
        case .working: return "working"
        case .needsPermission: return "needsPermission"
        case .idle: return "idle"
        case .ended: return "ended"
        }
    }

    var text: String {
        switch self {
        case .starting: return "啟動中"
        case .working: return "工作中"
        case .needsPermission: return "要你批准"
        case .idle: return "等你說話"
        case .ended(let why): return why
        }
    }
}

struct Tag: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay(Capsule().stroke(.secondary.opacity(0.4)))
    }
}

/// A ScrollView that is as tall as its content, up to `maxHeight` (a bare
/// ScrollView collapses to zero height inside a menu-bar window).
struct FittingScroll<Content: View>: View {
    var maxHeight: CGFloat
    @ViewBuilder var content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView {
            content.background(GeometryReader { g in
                Color.clear.preference(key: HeightKey.self, value: g.size.height)
            })
        }
        .frame(height: min(max(height, 1), maxHeight))
        .onPreferenceChange(HeightKey.self) { height = $0 }
    }
}

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Text editor with a placeholder, a minimum height and a focus ring.
struct PromptEditor: View {
    @Binding var text: String
    var placeholder: String
    var minHeight: CGFloat = 80
    var focused: FocusState<Bool>.Binding
    var tint: Color = .accentColor

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .focused(focused)
                .frame(minHeight: minHeight)
                .accessibilityLabel(placeholder)
            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 1)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused.wrappedValue ? tint : tint.opacity(0.35),
                                                          lineWidth: focused.wrappedValue ? 2 : 1))
    }
}

/// Neutral default name for new work: never derived from the prompt, so prompt
/// text can't leak through session names (logs, minimal-mode hubs).
func defaultWorkName() -> String {
    let f = DateFormatter()
    f.dateFormat = "MM/dd HH:mm"
    return "總機 \(f.string(from: Date()))"
}
