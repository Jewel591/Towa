import SwiftUI

enum ThemePreference: String, CaseIterable, Sendable {
    static let storageKey = "appearance.theme"

    case automatic
    case light
    case dark

    var colorScheme: ColorScheme? {
        switch self {
        case .automatic: nil
        case .light: .light
        case .dark: .dark
        }
    }
}
