import AppKit
import SwiftUI
import WebKit

/// The existing web board (each realm's view port) in a window.
struct BoardView: View {
    @EnvironmentObject var store: Store
    @State private var realm = ""

    private var realms: [String] { store.state?.views.keys.sorted() ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if !realm.isEmpty {
                    RealmBadge(realm: realm, label: store.state?.realmLabel(realm) ?? realm)
                }
                if realms.count > 1 {
                    Picker("看板", selection: $realm) {
                        ForEach(realms, id: \.self) { r in Text(store.state?.realmLabel(r) ?? r).tag(r) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                Spacer()
            }
            .padding(8)
            .background(realmColor(realm).opacity(0.10))
            Rectangle().fill(realmColor(realm)).frame(height: 2).accessibilityHidden(true)
            if store.demo {
                Text("示範模式不連到看板。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let port = store.state?.views[realm], let url = URL(string: "http://localhost:\(port)/") {
                WebView(url: url, zoom: store.fontScale).id(url)
            } else {
                Text("這台沒有設定看板（config 的 [realms.*] view_port）。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .onAppear {
            if let r = store.boardRealm, realms.contains(r) { realm = r } else if realm.isEmpty { realm = realms.first ?? "" }
        }
        .onChange(of: store.boardRealm) { if let r = store.boardRealm, realms.contains(r) { realm = r } }
        .onChange(of: realms) { if !realms.contains(realm) { realm = realms.first ?? "" } }
    }
}

struct WebView: NSViewRepresentable {
    let url: URL
    var zoom: Double = 1

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let w = WKWebView()
        w.uiDelegate = context.coordinator
        w.navigationDelegate = context.coordinator
        w.pageZoom = zoom
        w.load(URLRequest(url: url))
        return w
    }

    func updateNSView(_ nsView: WKWebView, context: Context) { nsView.pageZoom = zoom }

    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate {
        /// Only web links leave the board, and only to the browser; other schemes
        /// (file:, custom app handlers) are dropped.
        private func openExternally(_ u: URL) {
            if let s = u.scheme?.lowercased(), s == "http" || s == "https" { NSWorkspace.shared.open(u) }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let u = navigationAction.request.url { openExternally(u) }
            return nil
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let u = navigationAction.request.url else { decisionHandler(.cancel); return }
            let local = ["localhost", "127.0.0.1"].contains(u.host ?? "") && ["http", "https"].contains(u.scheme ?? "")
            if local || u.scheme == "about" {
                decisionHandler(.allow)
            } else {
                if navigationAction.navigationType == .linkActivated { openExternally(u) }
                decisionHandler(.cancel)
            }
        }
    }
}
