import SwiftUI
import UIKit

/// Values from the approved mockup. Spacing is in multiples of 4.
enum Space {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 24
    static let xxxl: CGFloat = 32
}

enum KoppiColor {
    /// Fills that carry white text. The same in light and dark.
    static let violet = Color(hex: 0x6252D9)
    /// Icons and text links: lighter in dark mode so it stays readable.
    static let accent = Color(light: 0x6252D9, dark: 0xB3AAFF)
    static let ink = Color(light: 0x111518, dark: 0xFFFFFF)
    static let secondary = Color(light: 0x6E6E73, dark: 0x98989F)
    static let background = Color(light: 0xFFFFFF, dark: 0x000000)
    static let tappable = Color(light: 0xF2F2F7, dark: 0x1C1C1E)
}

extension Card.Tint {
    var fill: Color {
        switch self {
        case .violet: KoppiColor.violet
        case .ocean: Color(hex: 0x97C8F2)
        case .mint: Color(hex: 0xAAD6A6)
        case .sun: Color(hex: 0xF2D680)
        case .bone: Color(hex: 0xF4BD98)
        case .ink, .lavender: Color(hex: 0xA8B0BD)
        case .berry: Color(hex: 0x8C3B5E)
        }
    }

    var foreground: Color {
        switch self {
        case .violet, .berry: .white
        default: Color(hex: 0x111518)
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(uiColor: UIColor(hex: hex))
    }

    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

extension Font {
    /// Medeo, scaling with the reader's text size.
    static func medeo(_ size: CGFloat, weight: Font.Weight = .regular,
                      relativeTo style: Font.TextStyle = .body) -> Font {
        .custom("Medeo Sans", size: size, relativeTo: style).weight(weight)
    }
}

extension Money {
    /// "$48", but "$4.50": cents only when there are some.
    var tidy: String {
        var scale = 1
        for _ in 0..<fractionDigits { scale *= 10 }
        return formatted(showsFraction: minorUnits % scale != 0)
    }
}

/// An amount that the privacy eye can hide.
struct Amount: View {
    let text: String
    @AppStorage("today.maskBalances") private var hidden = false

    init(_ money: Money, tidy: Bool = false) {
        text = tidy ? money.tidy : money.formatted()
    }

    init(text: String) { self.text = text }

    var body: some View {
        if hidden {
            Text(verbatim: "••••")
                .accessibilityLabel(Text("Hidden amount"))
        } else {
            Text(verbatim: text)
                .monospacedDigit()
        }
    }
}
