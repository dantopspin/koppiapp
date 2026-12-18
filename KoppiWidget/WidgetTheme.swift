import SwiftUI
import UIKit
import WidgetKit

/// The widget extension can't see the app's design system, so the few values it
/// needs live here. They mirror DESIGN.md: violet with white on it, Medeo everywhere.
enum WidgetPalette {
    static let violet = Color(hex: 0x6252D9)
    /// Violet text on a black Island.
    static let lilac = Color(hex: 0xA99CFF)
    /// The bar once today's number is spent.
    static let over = Color(hex: 0xA0001C)
    static let card = Color(light: 0xFFFFFF, dark: 0x1C1C1E)
    static let row = Color(light: 0xEEEDFF, dark: 0x2C2C2E)
    static let secondary = Color(light: 0x6E6E73, dark: 0xAEAEB2)
    static let islandSecondary = Color(hex: 0xAEAEB2)
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

extension Font {
    /// Registered through `UIAppFonts` in this extension's Info.plist.
    static func medeo(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom("Medeo Sans", size: size).weight(weight)
    }
}

extension WidgetSnapshot {
    private var scale: Int {
        (0..<fractionDigits).reduce(1) { value, _ in value * 10 }
    }

    /// "$48" for whole amounts, "$4.50" when there are cents. Same rule as the app.
    func tidy(_ minorUnits: Int) -> String {
        Self.narrow(minorUnits, code: currencyCode, digits: fractionDigits, showsFraction: minorUnits % scale != 0)
    }

    /// "$48" rounded to a whole unit, for the small Lock Screen circle.
    func whole(_ minorUnits: Int) -> String {
        let rounded = (minorUnits + scale / 2) / scale * scale
        return Self.narrow(rounded, code: currencyCode, digits: fractionDigits, showsFraction: false)
    }

    /// The short symbol ("$", not "US$"), like the app's main currency.
    static func narrow(_ minorUnits: Int, code: String, digits: Int, showsFraction: Bool) -> String {
        guard (0...9).contains(digits) else { return "—" }
        var divisor = Decimal(1)
        for _ in 0..<digits { divisor *= 10 }
        let style = Decimal.FormatStyle.Currency(code: code, locale: .current)
            .presentation(.narrow)
            .precision(.fractionLength(showsFraction ? digits : 0))
        return (Decimal(minorUnits) / divisor).formatted(style)
    }

    /// How much of today's number is gone, 0 to 1.
    var spentFraction: Double {
        guard dailyAmount > 0 else { return isOver ? 1 : 0 }
        return min(1, max(0, 1 - Double(remainingToday) / Double(dailyAmount)))
    }

    var daysLine: String {
        switch daysUntilPayday {
        case 0: String(localized: "Payday today")
        default: String(localized: "\(daysUntilPayday) days to payday")
        }
    }
}

/// A thin rounded bar. White on violet, dark red once today's number is spent.
struct SpendBar: View {
    let fraction: Double
    let isOver: Bool
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.black.opacity(0.22))
                Capsule()
                    .fill(isOver ? WidgetPalette.over : Color.white)
                    .frame(width: max(height, proxy.size.width * fraction))
                    .opacity(fraction > 0 || isOver ? 1 : 0)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}
