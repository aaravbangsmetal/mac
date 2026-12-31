import SwiftUI

/// Reply-language picker shared by General, Voice and Onboarding.
@MainActor
struct LanguagePicker: View {
    @Binding var language: String
    var title: String?

    var body: some View {
        Picker(title ?? L10n.shared.t(.settingsLanguage), selection: $language) {
            ForEach(options) { option in
                Text(option.name).tag(option.code)
            }
        }
        .pickerStyle(.menu)
    }

    /// Includes the current value even if it is not in the built-in list, so a
    /// previously saved code never shows an empty picker.
    private var options: [LanguageOption] {
        let known = SettingsStore.languages
        if known.contains(where: { $0.code == language }) {
            return known
        }
        return known + [LanguageOption(code: language, name: language)]
    }
}
