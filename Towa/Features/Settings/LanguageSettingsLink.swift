import SwiftUI

#if os(iOS)
import UIKit

/// 语言由系统设置管理。这一行跳出 App，所以标题保持正文色，行尾用外链箭头而不是进入下一级的箭头。
struct LanguageSettingsLink: View {
    private var currentLanguage: String {
        let identifier = Bundle.main.preferredLocalizations.first ?? "en"
        return Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    var body: some View {
        Button(action: openLanguageSettings) {
            LabeledContent {
                HStack(spacing: 6) {
                    Text(verbatim: currentLanguage)
                    Image(systemName: "arrow.up.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            } label: {
                Text("Language").foregroundStyle(Color.primary)
            }
        }
        .accessibilityHint("Opens Settings")
    }

    private func openLanguageSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
#endif
