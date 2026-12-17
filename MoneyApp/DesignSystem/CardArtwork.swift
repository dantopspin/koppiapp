import SwiftUI

/// What a card can be dressed with: the colours, symbols and patterns on the Edit card board.
enum CardStyle {
    static let tints: [(tint: Card.Tint, name: String)] = [
        (.ocean, "Sky"), (.mint, "Sage"), (.sun, "Butter"), (.bone, "Peach"), (.lavender, "Slate"),
        (.navy, "Navy"), (.forest, "Forest"), (.cocoa, "Cocoa"), (.berry, "Berry"), (.graphite, "Graphite"),
    ]

    /// SF Symbol names, saved on the card as they are.
    static let symbols: [(symbol: String?, name: String)] = [
        (nil, "None"), ("house", "Home"), ("paperplane", "Plane"), ("banknote", "Savings"), ("cart", "Cart"),
        ("heart", "Heart"), ("car", "Car"), ("gift", "Gift"), ("briefcase", "Work"), ("pawprint", "Pet"),
    ]

    static let patterns: [(pattern: String?, name: String)] = [
        (nil, "Plain"), ("waves", "Waves"), ("dots", "Dots"), ("lines", "Lines"), ("rings", "Rings"),
    ]
}

/// The faint drawing on a card, strongest on the right so it stays clear of the name.
struct CardPattern: View {
    let pattern: String?
    let color: Color

    var body: some View {
        if let pattern {
            Canvas { context, size in
                let ink = GraphicsContext.Shading.color(color)
                switch pattern {
                case "waves":
                    for y in stride(from: 10, through: size.height, by: 18) {
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: y))
                        var up = true
                        for x in stride(from: 0, to: size.width, by: 20) {
                            path.addQuadCurve(to: CGPoint(x: x + 20, y: y),
                                              control: CGPoint(x: x + 10, y: up ? y - 8 : y + 8))
                            up.toggle()
                        }
                        context.stroke(path, with: ink, lineWidth: 2)
                    }
                case "dots":
                    for x in stride(from: 8, through: size.width, by: 16) {
                        for y in stride(from: 8, through: size.height, by: 16) {
                            context.fill(Path(ellipseIn: CGRect(x: x - 2, y: y - 2, width: 4, height: 4)), with: ink)
                        }
                    }
                case "lines":
                    for x in stride(from: 0, through: size.width + size.height, by: 14) {
                        var path = Path()
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x - size.height, y: size.height))
                        context.stroke(path, with: ink, lineWidth: 2)
                    }
                case "rings":
                    for radius in stride(from: 20, through: size.width, by: 18) {
                        let ring = CGRect(x: size.width - radius, y: -radius, width: radius * 2, height: radius * 2)
                        context.stroke(Path(ellipseIn: ring), with: ink, lineWidth: 2)
                    }
                default:
                    break
                }
            }
            .opacity(0.22)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0.05), .init(color: .black, location: 1)],
                                 startPoint: .leading, endPoint: .trailing))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// The card's own symbol, ahead of its name. Nothing when it has none.
struct CardSymbol: View {
    let symbol: String?
    var size: CGFloat = 15

    var body: some View {
        if let symbol {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .accessibilityHidden(true)
        }
    }
}
