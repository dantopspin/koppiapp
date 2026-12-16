import Foundation

/// A short message in the tab bar's bottom accessory when something the person
/// asked for didn't work, with a way to try again. Only for requests they made
/// (pull to refresh); background retries stay quiet, so being offline doesn't nag.
enum StatusNotice: Equatable, Sendable {
    case ratesFailed
    case syncFailed
    case paymentNeedsMatchingCard
    /// A shared plan kept in another currency. Its number can't cross over.
    case sharedCurrencyMismatch(shared: String, mine: String)

    var message: LocalizedStringResource {
        switch self {
        case .ratesFailed: "Couldn't update exchange rates"
        case .syncFailed: "Couldn't sync the shared plan"
        case .paymentNeedsMatchingCard: "Payment not saved. Check the card and currency."
        case .sharedCurrencyMismatch(let shared, let mine):
            "That plan is in \(shared) and yours is in \(mine), so its number stays separate"
        }
    }

    var systemImage: String {
        switch self {
        case .ratesFailed: "arrow.triangle.2.circlepath"
        case .syncFailed: "person.2.slash"
        case .sharedCurrencyMismatch, .paymentNeedsMatchingCard: "exclamationmark.triangle"
        }
    }

    /// Whether trying again could change anything. A currency that doesn't match
    /// won't match on a second go, so offering Try again would be a lie.
    var isRetryable: Bool {
        switch self {
        case .ratesFailed, .syncFailed: true
        case .sharedCurrencyMismatch, .paymentNeedsMatchingCard: false
        }
    }
}
