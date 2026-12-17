import SwiftUI
import Testing
@testable import Towa

@MainActor
struct ThemePreferenceTests {
    @Test
    func automaticFollowsTheSystemAppearance() {
        #expect(ThemePreference.automatic.colorScheme == nil)
    }

    @Test
    func explicitPreferencesMapToSwiftUIColorSchemes() {
        #expect(ThemePreference.light.colorScheme == .light)
        #expect(ThemePreference.dark.colorScheme == .dark)
    }

    @Test
    func persistedRawValuesRemainStable() {
        #expect(ThemePreference.automatic.rawValue == "automatic")
        #expect(ThemePreference.light.rawValue == "light")
        #expect(ThemePreference.dark.rawValue == "dark")
        #expect(ThemePreference(rawValue: "automatic") == .automatic)
    }
}
