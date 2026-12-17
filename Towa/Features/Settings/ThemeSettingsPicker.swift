import SwiftUI

struct ThemeSettingsPicker: View {
    @AppStorage(ThemePreference.storageKey)
    private var themePreference = ThemePreference.automatic

    var body: some View {
        Picker("Theme", selection: $themePreference) {
            Text("Automatic").tag(ThemePreference.automatic)
            Text("Light").tag(ThemePreference.light)
            Text("Dark").tag(ThemePreference.dark)
        }
        #if os(iOS)
        .pickerStyle(.navigationLink)
        #else
        .pickerStyle(.menu)
        #endif
    }
}
