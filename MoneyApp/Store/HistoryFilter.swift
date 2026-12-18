import Foundation

enum HistoryFilter: String, CaseIterable, Identifiable, Hashable {
    case all, moneyOut, moneyIn, moves

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .all: "Everything"
        case .moneyOut: "Money out"
        case .moneyIn: "Money in"
        case .moves: "Moves"
        }
    }

    var symbol: String {
        switch self {
        case .all: "list.bullet"
        case .moneyOut: "arrow.up.right"
        case .moneyIn: "arrow.down.left"
        case .moves: "arrow.left.arrow.right"
        }
    }

    func includes(_ payment: Payment) -> Bool {
        switch self {
        case .all: true
        case .moneyOut: payment.kind == .moneyOut
        case .moneyIn: payment.kind == .moneyIn
        case .moves: payment.kind == .move
        }
    }
}
