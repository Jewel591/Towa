import SwiftUI

// 交给系统处理按住、移出和取消。每次触发都发送一对完整的按下和松开事件。
struct DesktopShortcutButton<Label: View>: View {
    let key: DesktopShortcut
    let send: ([DesktopInput]) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button { send(key.events) } label: { label() }
            .buttonRepeatBehavior(key.repeatsWhileHeld ? .enabled : .disabled)
    }
}

struct DesktopKeyboard: View {
    let send: ([DesktopInput]) -> Void
    @Binding var prompt: PromptDraft
    let connected: Bool
    let apps: DesktopApps?
    let shortcutApp: DesktopApp?
    let supportsSymbols: Bool
    let supportsCaret: Bool
    let openCaret: () -> Void
    let voice: VoiceDraft
    let canDictate: Bool
    let startVoice: (Locale) -> Void
    @AppStorage("desktop.draftLanguage") private var language = ""
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selection: TextSelection?
    @State private var inlineSelection: TextSelection?
    @State private var showUncertain = false
    let submitDraft: () -> Void
    @FocusState private var focused: Bool
    @State private var expanded = false
    @State private var editingKeys: ShortcutContext?
    @State private var sent = 0
    @AppStorage("desktop.symbolKeys") private var symbols = DesktopSymbols()
    @AppStorage("desktop.customKeys") private var savedKeys = ""
    @AppStorage("desktop.hiddenKeys") private var hiddenKeys = ""

    private func keyLabel(_ title: String, code: Int) -> some View {
        HStack(spacing: 2) {
            if code == 40 {
                if title.count > 1 { Text(verbatim: String(title.dropLast())) }
                Image(systemName: "return").accessibilityLabel(Text(verbatim: "Enter"))
            } else {
                Text(verbatim: title)
            }
        }
    }

    private var shortcuts: some View {
        let groups = DesktopShortcut.groups(saved: savedKeys, hidden: hiddenKeys)
        return ScrollView(.horizontal) {
            HStack(spacing: 5) {
                if let app = shortcutApp {
                    AppShortcutButtons(bundle: app.bundle, global: savedKeys, send: send, label: keyLabel)
                        .id(app.bundle)
                }
                ForEach(groups.leading) { key in
                    DesktopShortcutButton(key: key, send: send) {
                        keyLabel(key.title, code: key.code).frame(minWidth: 22, minHeight: 26)
                    }
                }
                if supportsSymbols, let app = shortcutApp {
                    ForEach(DesktopSymbol.allCases.filter { symbols.shown($0, in: app.bundle) }, id: \.self) { symbol in
                        Button { send([symbol.event(bundle: app.bundle)]) } label: {
                            Text(verbatim: symbol.rawValue).frame(minWidth: 22, minHeight: 26)
                        }
                    }
                }
                ForEach(groups.trailing) { key in
                    DesktopShortcutButton(key: key, send: send) {
                        keyLabel(key.title, code: key.code).frame(minWidth: 22, minHeight: 26)
                    }
                    if key.code == 79, key.mods == 0, supportsCaret {
                        Button {
                            focused = false
                            openCaret()
                        } label: {
                            Image(systemName: "character.cursor.ibeam").frame(minWidth: 22, minHeight: 26)
                        }
                        .accessibilityLabel("Move Cursor")
                    }
                }
                Button { editingKeys = ShortcutContext(app: shortcutApp) } label: {
                    Image(systemName: "command.square").frame(minWidth: 22, minHeight: 26)
                }
                .accessibilityLabel("Edit Shortcuts")
            }
            // 按键用系统的玻璃按钮，不自绘底色。
            .buttonStyle(.glass)
            .buttonBorderShape(.roundedRectangle(radius: 12))
        }
        .scrollIndicators(.hidden)
        // 玻璃按下时可越过按键行的上下边界，横向仍裁在应用切换按钮之前。
        .contentMargins(.horizontal, 6, for: .scrollContent)
        .scrollClipDisabled()
        .padding(.vertical, 10)
        .clipped()
        .padding(.vertical, -10)
        .id(shortcutApp?.bundle)
    }

    private var draftVoiceButton: some View {
        Button {
            switch voice.phase {
            case .idle:
                focused = false
                startVoice(language.isEmpty ? .current : Locale(identifier: language))
            case .preparing, .finishing: voice.cancel()
            case .listening: voice.finish()
            }
        } label: {
            Group {
                switch voice.phase {
                case .idle: Image(systemName: "mic")
                case .preparing, .finishing: ProgressView()
                case .listening: Image(systemName: "stop.circle.fill").foregroundStyle(.red)
                }
            }
            .font(.title3)
            .frame(width: 40, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(voice.busy ? "Stop Draft Dictation" : "Dictate Draft")
        .disabled(!voice.busy && (!canDictate || prompt.pending != nil || prompt.awaitingResponse))
        .contextMenu {
            if !voice.busy {
                Picker("Language", selection: $language) {
                    Text("Automatic").tag("")
                    ForEach(["zh-Hans-CN", "zh-Hant-TW", "zh-Hant-HK", "en-US", "ja-JP", "ko-KR", "de-DE", "fr-FR", "es-ES", "pt-BR"], id: \.self) { id in
                        Text(verbatim: Locale.current.localizedString(forIdentifier: id) ?? id).tag(id)
                    }
                }
            }
        }
    }

    @ViewBuilder private var voiceStatus: some View {
        switch voice.phase {
        case .idle: EmptyView()
        case .preparing: Text("Preparing on-device dictation…")
        case .listening: Text("Listening on this device. Tap Stop to review.")
        case .finishing: Text("Finishing dictation…")
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            if voice.busy {
                voiceStatus.font(.caption).foregroundStyle(.secondary)
            } else if prompt.tooLong {
                Text("Text exceeds 64 KB. Send it in smaller parts.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if prompt.needsReview {
                HStack {
                    Button("Check Last Text on Mac") { showUncertain = true }
                    Spacer()
                    Button("Dismiss") { prompt.dismissReview() }
                }.font(.footnote)
            } else if prompt.pending != nil || prompt.awaitingResponse {
                Text(prompt.pending != nil ? "Sending text…" : "Waiting for connection response…")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                if let apps { AppStackButton(model: apps) }
                if let apps, apps.expanded {
                    DesktopAppShelf(model: apps)
                } else {
                    shortcuts
                }
            }
            .frame(height: 44)
            .disabled(!connected)
            .animation(reduceMotion ? nil : .snappy, value: apps?.expanded)
            HStack {
                PasteButton(payloadType: String.self) { strings in
                    prompt.text = PromptText.append(strings, to: prompt.text)
                }
                .labelStyle(.iconOnly)
                .disabled(voice.busy)
                HStack(alignment: .bottom, spacing: 4) {
                    TextField("Draft", text: $prompt.text, selection: $inlineSelection, axis: .vertical)
                        .focused($focused)
                        .lineLimit(1...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if prompt.text.isEmpty && prompt.pending == nil && prompt.recent != nil {
                        Button { prompt.restore() } label: { Image(systemName: "arrow.uturn.backward") }
                            .accessibilityLabel("Restore Last Text")
                    } else {
                        Button { expanded = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                            .accessibilityLabel("Expand Draft")
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .padding(.leading, 14)
                .padding(.trailing, 10)
                .padding(.vertical, 9)
                .glassEffect(.regular, in: .rect(cornerRadius: 20))
                .disabled(voice.busy)
                draftVoiceButton
                Button {
                    sent += 1
                    submitDraft()
                } label: { Image(systemName: "arrow.up.circle.fill").font(.title) }
                .accessibilityLabel("Send Text")
                .disabled(voice.busy || !connected || !prompt.canSubmit)
            }
            .toolbar {
                // 收起键盘放在键盘上方的系统工具栏里，不占输入行。
                ToolbarItemGroup(placement: .keyboard) {
                    if focused {
                        Spacer()
                        Button { focused = false } label: { Image(systemName: "keyboard.chevron.compact.down") }
                            .accessibilityLabel("Hide Keyboard")
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .sensoryFeedback(.impact(weight: .light), trigger: sent)
        .onDisappear {
            if voice.phase == .preparing { voice.cancel() }
            else if voice.phase == .listening { voice.finish() }
        }
        .alert("Draft Dictation", isPresented: Binding(get: { voice.failure != nil }, set: { if !$0 { voice.failure = nil } }), presenting: voice.failure) { failure in
            if failure == .permission {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
            Button("OK", role: .cancel) {}
        } message: { failure in
            switch failure {
            case .permission: Text("Check microphone access in Settings, then try again.")
            case .silence: Text("No speech detected. Try again.")
            case .language: Text("Touch and hold the microphone to choose another language.")
            case .unavailable: Text("Dictation stopped. Review your draft and try again.")
            case .download: Text("Check your connection to download the dictation language, then try again.")
            }
        }
        .sheet(isPresented: $expanded) {
            NavigationStack {
                TextEditor(text: $prompt.text, selection: $selection)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal)
                    .safeAreaInset(edge: .top) {
                        if !connected { Label("Reconnecting…", systemImage: "wifi.slash").font(.footnote) }
                    }
                    .navigationTitle("Draft")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { expanded = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showUncertain) {
            NavigationStack {
                Form {
                    Text("The connection was interrupted. Check your Mac before sending again.")
                    Text(verbatim: prompt.recent ?? "").textSelection(.enabled).monospaced()
                    if prompt.text.isEmpty {
                        Button("Restore to Draft") { prompt.restore(); showUncertain = false }
                    }
                    Button("Keep Current Draft") { prompt.dismissReview(); showUncertain = false }
                }
                .navigationTitle("Last Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) { CloseButton { showUncertain = false } }
                }
            }
        }
        .sheet(item: $editingKeys) { context in
            ShortcutEditor(context: context, supportsSymbols: supportsSymbols)
        }
    }
}

/// 打开编辑器时固定目标，Mac 随后切换前台不会把正在编辑的配置写到另一个应用。
private struct ShortcutContext: Identifiable {
    let app: DesktopApp?
    var id: String { app?.bundle ?? "" }
}

private struct AppShortcutButtons<Label: View>: View {
    let bundle: String
    let global: String
    let send: ([DesktopInput]) -> Void
    let label: (String, Int) -> Label
    @AppStorage private var saved: String
    @AppStorage private var hidden: String

    init(bundle: String, global: String, send: @escaping ([DesktopInput]) -> Void, label: @escaping (String, Int) -> Label) {
        self.bundle = bundle
        self.global = global
        self.send = send
        self.label = label
        _saved = AppStorage(wrappedValue: "", "desktop.customKeys." + bundle)
        _hidden = AppStorage(wrappedValue: "", "desktop.hiddenKeys." + bundle)
    }

    var body: some View {
        ForEach(DesktopShortcut.scoped(saved: saved, hidden: hidden, global: global)) { key in
            Button { send([key.scopedEvent(bundle: bundle)]) } label: {
                label(key.title, key.code).frame(minWidth: 22, minHeight: 26)
            }
        }
    }
}

private struct ShortcutEditor: View {
    let context: ShortcutContext
    @Environment(\.dismiss) private var dismiss
    @State private var mods = 8
    @State private var code = 19
    @State private var appOnly = false
    @AppStorage("desktop.customKeys") private var globalKeys = ""
    @AppStorage("desktop.hiddenKeys") private var globalHidden = ""
    @AppStorage private var appKeys: String
    @AppStorage private var appHidden: String

    let supportsSymbols: Bool
    @AppStorage("desktop.symbolKeys") private var symbols = DesktopSymbols()
    private var symbolScope: String? { appOnly ? context.app?.bundle : nil }

    init(context: ShortcutContext, supportsSymbols: Bool) {
        self.supportsSymbols = supportsSymbols
        self.context = context
        _appKeys = AppStorage(wrappedValue: "", "desktop.customKeys." + context.id)
        _appHidden = AppStorage(wrappedValue: "", "desktop.hiddenKeys." + context.id)
    }

    private var savedKeys: String {
        get { appOnly ? appKeys : globalKeys }
        nonmutating set {
            if appOnly { appKeys = newValue } else { globalKeys = newValue }
        }
    }

    private var hiddenKeys: String {
        get { appOnly ? appHidden : globalHidden }
        nonmutating set {
            if appOnly { appHidden = newValue } else { globalHidden = newValue }
        }
    }

    private var shortcuts: [DesktopShortcut] { DesktopShortcut.decode(savedKeys) }
    private var selection: DesktopShortcut { DesktopShortcut(code: code, mods: mods) }

    private func shown(_ shortcut: DesktopShortcut) -> Binding<Bool> {
        Binding(get: {
            !DesktopShortcut.decodeAny(hiddenKeys).contains(shortcut)
        }, set: { visible in
            var hidden = DesktopShortcut.decodeAny(hiddenKeys).filter { $0 != shortcut }
            if !visible { hidden.append(shortcut) }
            hiddenKeys = DesktopShortcut.encode(hidden)
        })
    }

    var body: some View {
        NavigationStack {
            Form {
                if let app = context.app {
                    Section {
                        Picker("Show In", selection: $appOnly) {
                            Text("All Apps").tag(false)
                            Text(verbatim: app.name).tag(true)
                        }
                        .pickerStyle(.segmented)
                    } footer: {
                        if appOnly { Text("These shortcuts appear before your global shortcuts when this app is active on your Mac.") }
                    }
                }
                Section {
                    HStack {
                        ForEach(DesktopShortcut.modifiers, id: \.1) { symbol, bit in
                            Toggle(isOn: Binding(get: { mods & bit != 0 }, set: { on in
                                mods = on ? mods | bit : mods & ~bit
                            })) {
                                Text(verbatim: symbol).frame(maxWidth: .infinity, minHeight: 30)
                            }
                            .toggleStyle(.button)
                            .accessibilityLabel(Text(DesktopShortcut.modifierName(bit)))
                        }
                    }
                    Picker("Key", selection: $code) {
                        ForEach(DesktopShortcut.keys, id: \.1) { name, value in
                            Text(verbatim: name).tag(value)
                        }
                    }
                    Button {
                        savedKeys = DesktopShortcut.encode(shortcuts + [selection])
                    } label: {
                        LabeledContent("Add Shortcut") { Text(verbatim: selection.title) }
                    }
                    .disabled(mods == 0 || shortcuts.contains(selection) || DesktopShortcut.builtIn.contains(selection)
                              || (appOnly && DesktopShortcut.decode(globalKeys).contains(selection)))
                } header: {
                    Text("New Shortcut")
                }
                if !shortcuts.isEmpty {
                    Section("My Shortcuts") {
                        ForEach(shortcuts) { shortcut in
                            Toggle(isOn: shown(shortcut)) { Text(verbatim: shortcut.title) }
                        }
                        .onDelete { offsets in
                            var list = shortcuts
                            let removed = offsets.map { list[$0] }
                            list.remove(atOffsets: offsets)
                            savedKeys = DesktopShortcut.encode(list)
                            hiddenKeys = DesktopShortcut.encode(DesktopShortcut.decodeAny(hiddenKeys).filter { !removed.contains($0) })
                        }
                        .onMove { source, destination in
                            var list = shortcuts
                            list.move(fromOffsets: source, toOffset: destination)
                            savedKeys = DesktopShortcut.encode(list)
                        }
                    }
                }
                if supportsSymbols {
                    Section {
                        ForEach(DesktopSymbol.allCases, id: \.self) { symbol in
                            Toggle(isOn: Binding(
                                get: { symbols.shown(symbol, in: symbolScope) },
                                set: { symbols.set(symbol, visible: $0, in: symbolScope) }
                            )) {
                                Text(verbatim: symbol.rawValue).font(.body.monospaced())
                            }
                        }
                        if symbols.hasOverrides(in: symbolScope) {
                            Button("Reset Symbols") { symbols.reset(in: symbolScope) }
                        }
                    } header: {
                        Text("Symbols")
                    } footer: {
                        Text("By default, / appears in all apps and $ and @ only in Codex. App settings take precedence.")
                    }
                }
                if !appOnly {
                    Section {
                        ForEach(DesktopShortcut.builtIn) { shortcut in
                            Toggle(isOn: shown(shortcut)) { Text(verbatim: shortcut.title) }
                        }
                    } header: {
                        Text("Built-In Keys")
                    } footer: {
                        Text("Keys you turn off are hidden from the shortcut bar.")
                    }
                }
            }
            .navigationTitle("Edit Shortcuts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !shortcuts.isEmpty {
                    ToolbarItem(placement: .topBarLeading) { EditButton() }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

struct DesktopCaretBar: View {
    let session: DesktopCaret
    let send: (DesktopInput) -> Void
    let retry: () -> Void
    let close: () -> Void
    @State private var unit = CaretUnit.character
    @State private var extending = false
    @State private var drag = CaretDrag()
    @GestureState private var dragging = false

    private func move(_ count: Int) {
        if let event = session.move(count, unit: unit, extending: extending) { send(event) }
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                if session.phase == .ready {
                    Picker("Move Cursor", selection: $unit) {
                        Text("Character").tag(CaretUnit.character)
                        Text("Word").tag(CaretUnit.word)
                        Text("Line Ends").tag(CaretUnit.line)
                    }
                    .pickerStyle(.segmented)
                    Toggle("Extend Selection", systemImage: "shift", isOn: $extending)
                        .toggleStyle(.button).labelStyle(.iconOnly)
                } else if session.phase == .waiting {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        if session.phase == .changed { Text("The Mac input field changed.") }
                        else { Text("Click an editable text field on your Mac or use the arrow keys.") }
                        Button("Try Again", action: retry)
                    }
                    .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                }
                CloseButton(action: close).buttonStyle(.bordered)
            }
            if session.phase == .ready {
                HStack(spacing: 6) {
                    Button("Move Left", systemImage: "arrow.left") { move(-1) }
                    Text("Slide to Move")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(.quaternary, in: Capsule())
                        .contentShape(Capsule())
                        .gesture(DragGesture(minimumDistance: 2)
                            .updating($dragging) { _, active, _ in active = true }
                            .onChanged { value in
                                let count = drag.steps(translation: value.translation.width)
                                move(count)
                            })
                        .onChange(of: dragging) { _, active in if !active { drag = CaretDrag() } }
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: move(1)
                            case .decrement: move(-1)
                            @unknown default: break
                            }
                        }
                    Button("Move Right", systemImage: "arrow.right") { move(1) }
                }
                .buttonStyle(.bordered).controlSize(.large).labelStyle(.iconOnly)
                .environment(\.layoutDirection, .leftToRight)
            }
        }
        .padding(12)
        .frame(maxWidth: 480)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }
}
