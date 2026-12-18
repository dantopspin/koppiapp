import SwiftUI
import CoreText

/// Koppi's look on the wrist: black screen, violet only on the ring, buttons and icons.
enum WatchTheme {
    /// Brand violet #6252D9 (rings, filled buttons).
    static let violet = Color(red: 0x62 / 255, green: 0x52 / 255, blue: 0xD9 / 255)
    /// Lighter violet #B3AAFF for small text and icons, readable on black.
    static let violetText = Color(red: 0xB3 / 255, green: 0xAA / 255, blue: 0xFF / 255)
    /// Ring track #26233F.
    static let track = Color(red: 0x26 / 255, green: 0x23 / 255, blue: 0x3F / 255)
}

enum WatchFont {
    /// Medeo is the app's font. It is used when MedeoSans-Variable.ttf is in this target;
    /// without it SwiftUI falls back to the system font, so nothing breaks.
    static func registerIfNeeded() {
        guard let url = Bundle.main.url(forResource: "MedeoSans-Variable", withExtension: "ttf") else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }

    static func medeo(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .custom("Medeo Sans", size: size).weight(weight)
    }
}

/// The approved Add button: a violet pill with a white label, 40 pt high.
struct WatchPillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(WatchTheme.violet, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}
