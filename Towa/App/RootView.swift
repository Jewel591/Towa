import SwiftUI

struct RootView: View {
    let onboarding: OnboardingModel
    let desktopDrafts: any DesktopDraftStorage
    let desktopRecords: MacRecordsModel
    let desktopLaunchConnection: DesktopLaunchConnection
    @State private var showSettings = false
    @State private var catalog = MacCatalog()
    @State private var navigation = DesktopNavigation()
    @State private var sound = SoundPlayback(renderer: .live())
    @State private var voiceDraft = VoiceDraft(source: .live(), recognizer: .local())
    @State private var microphone = DesktopMicrophone(source: .live())

    var body: some View {
        // 导航容器由 DesktopView 自己持有：窄屏是导航栈，宽屏是分栏，会话时画布占满窗口。
        DesktopView(draftStorage: desktopDrafts, records: desktopRecords, launchConnection: desktopLaunchConnection,
                    catalog: catalog, microphone: microphone, voiceDraft: voiceDraft, sound: sound, navigation: navigation,
                    processResources: ProcessResources.current, copySelection: { text in
                        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                    }, blocked: onboarding.isPresented, showSettings: $showSettings) {
            SettingsView(draftStorage: desktopDrafts, records: desktopRecords)
        }
        // 首次引导排在全部启动弹层之前：引导期间不搜索设备、不自动连接，也不放行其他弹层。
        .fullScreenCover(isPresented: Binding(get: { onboarding.isPresented }, set: { _ in })) {
            SetupGuide(firstRun: true) {
                onboarding.complete()
            }
        }
    }
}
