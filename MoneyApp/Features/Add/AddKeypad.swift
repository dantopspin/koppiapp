import SwiftUI

/// Apple has no calculator keypad, so this one is Koppi's own.
struct AddKeypad: View {
    let model: AddPaymentModel

    private struct Pad: Identifiable {
        let label: String
        let name: String
        let key: AmountInput.Key
        var id: String { label }
        var isOperator: Bool {
            if case .operation = key { return true }
            return false
        }
    }

    private static let rows: [[Pad]] = {
        func digit(_ n: Int) -> Pad { Pad(label: "\(n)", name: "\(n)", key: .digit(n)) }
        func op(_ o: AmountInput.Operator, _ name: String) -> Pad { Pad(label: o.symbol, name: name, key: .operation(o)) }
        return [
            [digit(1), digit(2), digit(3), op(.add, "Add")],
            [digit(4), digit(5), digit(6), op(.subtract, "Subtract")],
            [digit(7), digit(8), digit(9), op(.multiply, "Multiply")],
            [Pad(label: ".", name: "Decimal point", key: .decimal), digit(0),
             Pad(label: "⌫", name: "Delete", key: .delete), op(.divide, "Divide")],
        ]
    }()

    var body: some View {
        VStack(spacing: Space.s) {
            ForEach(Self.rows.indices, id: \.self) { index in
                HStack(spacing: Space.s) {
                    ForEach(Self.rows[index]) { pad in
                        key(pad)
                    }
                }
                // Shorter keys on small phones, never under the 44 point target;
                // taller on big ones so the screen has no empty band.
                .frame(minHeight: 44, maxHeight: 80)
            }
        }
    }

    private func key(_ pad: Pad) -> some View {
        Button {
            model.press(pad.key)
        } label: {
            Text(verbatim: pad.label)
                .font(.medeo(pad.isOperator ? 24 : 22, weight: .semibold))
                .foregroundStyle(pad.isOperator ? KoppiColor.accent : KoppiColor.ink)
                .frame(maxWidth: pad.isOperator ? 64 : .infinity, maxHeight: .infinity)
                .background(pad.isOperator ? Color(light: 0xECEAFF, dark: 0x2A2650) : Color(light: 0xF4F4F5, dark: 0x1C1C1E),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: pad.name))
    }
}
