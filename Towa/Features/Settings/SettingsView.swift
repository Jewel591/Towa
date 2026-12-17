import SwiftUI

struct SettingsView: View {
    var draftStorage: (any DesktopDraftStorage)? = nil
    var records: MacRecordsModel? = nil
    @AppStorage("desktop.awake") private var awake = true
    @AppStorage("desktop.auto") private var auto = false
    @AppStorage("desktop.resume") private var resume = 120
    @AppStorage("desktop.width") private var width = 0
    @AppStorage("desktop.fps") private var fps = 30
    @AppStorage("desktop.kbps") private var kbps = 12000

    var body: some View {
        Form {
            Section("Connection") {
                Toggle("Keep Screen Awake While Connected", isOn: $awake)
                Toggle("Connect to Last Mac on Launch", isOn: $auto)
                Picker("Reconnect After Leaving", selection: $resume) {
                    Text("Never").tag(0)
                    Text("Within 30 Seconds").tag(30)
                    Text("Within 2 Minutes").tag(120)
                    Text("Within 10 Minutes").tag(600)
                }
            }

            Section {
                VideoQualityPickers(width: $width, fps: $fps, kbps: $kbps)
            } header: {
                Text("Video")
            } footer: {
                Text("You can also change these while connected. When mirroring, your Mac controls the display size.")
            }

            Section("Pointer & Scrolling") {
                PointerOptions()
            }

            if let draftStorage, let records {
                Section {
                    NavigationLink("Draft") { LocalDraftList(storage: draftStorage) }
                    NavigationLink("All Sessions") {
                        List {
                            ForEach(MacActivity.years(records.sessions, calendar: .current)) { year in
                                Section(String(year.year)) {
                                    ForEach(year.sessions) { session in
                                        VStack(alignment: .leading) {
                                            Text(verbatim: session.host)
                                            MacSessionRow(session: session)
                                        }
                                    }
                                }
                            }
                            if records.sessions.isEmpty { Text("No sessions yet") }
                        }
                        .navigationTitle("All Sessions")
                        .onAppear { records.reload() }
                    }
                }
            }

            Section("Appearance") {
                ThemeSettingsPicker()
                #if os(iOS)
                LanguageSettingsLink()
                #endif
            }

            Section("About") {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            }
        }
        .navigationTitle("Settings")
    }
}

#Preview {
    NavigationStack {
        SettingsView()
    }
}

@MainActor @Observable private final class LocalDraftArchive {
    let storage: any DesktopDraftStorage
    var entries = [LocalDraftEntry]()
    var error: String?
    init(storage: any DesktopDraftStorage) { self.storage = storage }
    func reload() {
        do { entries = try storage.localEntries(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

private struct LocalDraftList: View {
    @State private var archive: LocalDraftArchive
    init(storage: any DesktopDraftStorage) { _archive = State(initialValue: LocalDraftArchive(storage: storage)) }
    var body: some View {
        List {
            if let error = archive.error {
                Text(verbatim: error)
                Button("Try Again") { archive.reload() }
            } else if archive.entries.isEmpty {
                ContentUnavailableView("No Saved Drafts", systemImage: "doc.text")
            }
            ForEach(archive.entries) { entry in
                Section {
                    if !entry.record.text.isEmpty {
                        Text(verbatim: entry.record.text).textSelection(.enabled)
                    }
                    if let uncertain = entry.record.uncertain {
                        LabeledContent("Last Text") { Text(verbatim: uncertain).textSelection(.enabled) }
                    }
                }
            }
        }
        .navigationTitle("Draft")
        .onAppear { archive.reload() }
    }
}
