import SwiftUI

/// The grouped-row look used across Settings: #f8f8f9 and 52pt tall.
struct SettingsRowStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(minHeight: 36)
            .listRowBackground(Color(light: 0xF8F8F9, dark: 0x1C1C1E))
    }
}

extension View {
    /// The shared look of a pushed Settings page built on a grouped `List`.
    func settingsPage(_ title: LocalizedStringKey) -> some View {
        listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(KoppiColor.background)
            .font(.medeo(15, relativeTo: .subheadline))
            .tint(KoppiColor.accent)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}
