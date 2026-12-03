import AppKit
import SwiftUI

/// New work: which account, which folder, what to do -- then either talk to it
/// here (default) or let it run in the background.
struct DispatchView: View {
    var onDone: (() -> Void)?
    @EnvironmentObject var store: Store
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @AppStorage("dispatch.profile") private var lastProfile = ""
    /// this draft's account: seeded once, never silently replaced
    @State private var profileLabel = ""
    @State private var folder = ""
    @State private var prompt = ""
    @State private var name = ""
    @State private var background = false
    @State private var remoteControl = true
    @State private var sending = false
    @State private var message: String?
    @State private var failed = false
    @FocusState private var promptFocused: Bool

    private var profiles: [ProfileInfo] { store.state?.profiles ?? [] }
    private var profile: ProfileInfo? { store.state?.profile(profileLabel) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("派新工作").sbFont(.title2, weight: .bold)

            section("用哪個帳號") {
                FlowChips(profiles: profiles, selected: profile?.label ?? "") { p in
                    profileLabel = p.label
                    lastProfile = p.label
                    folder = UserDefaults.standard.string(forKey: "dispatch.folder.\(p.label)") ?? ""
                }
                if profile == nil && !profileLabel.isEmpty {
                    Label("「\(profileLabel)」已經不在設定裡了，請重新選一個帳號。", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).sbFont(.callout)
                }
                if let p = profile {
                    HStack(spacing: 6) {
                        RealmBadge(realm: p.realm, label: store.state?.realmLabel(p.realm) ?? p.realm)
                        Text("這個工作會用「\(p.label)」帳號，記在\(store.state?.realmLabel(p.realm) ?? p.realm)那邊。")
                            .sbFont(.callout).foregroundStyle(.secondary)
                    }
                }
            }

            section("在哪個資料夾") {
                HStack {
                    Picker("資料夾", selection: $folder) {
                        if folder.isEmpty { Text("選一個資料夾").tag("") }
                        ForEach(folderChoices, id: \.self) { d in
                            Text((d as NSString).abbreviatingWithTildeInPath).tag(d)
                        }
                    }
                    .labelsHidden()
                    Button("其他資料夾…") { chooseFolder() }
                }
                Text("只能選這個帳號信任過的資料夾。新資料夾要先在終端機用這個帳號開一次 claude，按「信任」。")
                    .sbFont(.caption1).foregroundStyle(.tertiary)
            }

            section("要做什麼") {
                PromptEditor(text: $prompt, placeholder: "例如：把 README 的安裝步驟補完整，跑過測試再跟我說結果",
                             minHeight: 120, focused: $promptFocused)
                    .disabled(sending)
            }

            DisclosureGroup("更多選項") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("在背景執行（關掉總機也會繼續）", isOn: $background)
                    if background {
                        Toggle("開 Remote Control，可以從網頁或手機接手", isOn: $remoteControl).padding(.leading, 20)
                    }
                    TextField("名稱（選填）", text: $name, prompt: Text(defaultWorkName()))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 280)
                }
                .padding(.top, 6)
            }
            .disabled(sending)

            HStack(spacing: 10) {
                if let message {
                    Label(message, systemImage: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(failed ? .red : .green)
                        .sbFont(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if sending { ProgressView().controlSize(.small) }
                Button("取消") { close() }.keyboardShortcut(.cancelAction)
                Button(sendLabel) { send() }
                    .buttonStyle(.borderedProminent)
                    .tint(realmColor(profile?.realm ?? ""))
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSend)
                    .help("⌘↩")
            }
        }
        .padding(22)
        .frame(width: 600)
        .sbScaled(store.fontScale)
        .onAppear {
            if profileLabel.isEmpty {
                profileLabel = store.state?.profile(lastProfile)?.label ?? profiles.first?.label ?? ""
            }
            if folder.isEmpty, let p = profile {
                folder = UserDefaults.standard.string(forKey: "dispatch.folder.\(p.label)") ?? ""
            }
            promptFocused = true
        }
    }

    private var sendLabel: String {
        let realm = profile.map { store.state?.realmLabel($0.realm) ?? $0.realm } ?? ""
        return background ? "用\(realm)帳號在背景開始" : "用\(realm)帳號開始對話"
    }

    private var folderChoices: [String] {
        var list = profile?.trustedDirs ?? []
        if !folder.isEmpty && !list.contains(folder) { list.insert(folder, at: 0) }
        return list
    }

    private var canSend: Bool {
        !sending && profile != nil && !folder.isEmpty && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).sbFont(.headline, weight: .semibold)
            content()
        }
    }

    private func send() {
        guard let p = profile else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue else {
            failed = true
            message = "找不到這個資料夾：\(folder)"
            return
        }
        // `claude -p` skips the trust prompt, so check trust here: the folder (or a
        // parent) must be one this account has trusted
        guard isTrusted(folder, by: p) else {
            failed = true
            message = "「\(p.label)」帳號還沒信任這個資料夾。請先在終端機進到那裡、用這個帳號開一次 claude，按「信任」。"
            return
        }
        UserDefaults.standard.set(folder, forKey: "dispatch.folder.\(p.label)")
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = name.trimmingCharacters(in: .whitespaces).isEmpty ? defaultWorkName() : name.trimmingCharacters(in: .whitespaces)
        if store.demo {
            failed = false
            message = "示範模式：不會真的開始"
            return
        }
        if !background {
            store.startChat(profile: p, folder: folder, prompt: text, name: label)
            close()
            activateApp()
            openWindow(id: "main")
            return
        }
        sending = true
        message = nil
        Task {
            let r = await Runner.dispatch(profile: p, folder: folder, name: label, prompt: text, remoteControl: remoteControl)
            sending = false
            switch r {
            case .success:
                failed = false
                message = "已在背景開始：\(label)"
                prompt = ""
                name = ""
                store.refresh()
            case .failure(let e):
                failed = true
                message = e.localizedDescription
            }
        }
    }

    private func close() {
        if let onDone { onDone() } else { dismissWindow(id: "dispatch") }
    }

    private func chooseFolder() {
        activateApp()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: folder.isEmpty ? NSHomeDirectory() : folder)
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }
}

/// Profiles as selectable chips, each in its realm's colour.
struct FlowChips: View {
    let profiles: [ProfileInfo]
    let selected: String
    let pick: (ProfileInfo) -> Void
    @EnvironmentObject var store: Store

    var body: some View {
        HStack(spacing: 8) {
            ForEach(profiles) { p in
                let on = p.label == selected
                Button { pick(p) } label: {
                    HStack(spacing: 6) {
                        Circle().fill(realmColor(p.realm)).frame(width: 8, height: 8)
                        Text(p.label).fontWeight(on ? .semibold : .regular)
                        Text(store.state?.realmLabel(p.realm) ?? p.realm).sbFont(.caption1).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(on ? realmColor(p.realm).opacity(0.18) : Color.secondary.opacity(0.08)))
                    .overlay(Capsule().stroke(on ? realmColor(p.realm) : Color.secondary.opacity(0.25), lineWidth: on ? 2 : 1))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(p.label)，\(store.state?.realmLabel(p.realm) ?? p.realm)帳號")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}
