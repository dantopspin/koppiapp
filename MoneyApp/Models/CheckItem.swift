import Foundation

/// Unauthenticated evidence from a user-authorized bank-message capture.
/// Reference digests are pseudonymous hints, not unique bank identities.
/// A parser revision records how the evidence was interpreted.
struct BankAlertEvidence: Codable, Hashable, Sendable {
    let parserRevision: Int
    let referenceDigest: String?
}

/// A payment the app caught (Apple Pay, bank alert, voice, photo, file)
/// that waits in the Check list until confirmed.
struct CheckItem: Identifiable, Hashable, Codable, Sendable {
    enum Source: String, Codable, Hashable, Sendable {
        case applePay, bankAlert, voice, photo, file

        var title: LocalizedStringResource {
            switch self {
            case .applePay: "Apple Pay"
            case .bankAlert: "Bank alert"
            case .voice: "Said it"
            case .photo: "Receipt photo"
            case .file: "File"
            }
        }

        var systemImage: String {
            switch self {
            case .applePay: "wave.3.right"
            case .bankAlert: "bell"
            case .voice: "waveform"
            case .photo: "camera"
            case .file: "doc"
            }
        }
    }

    /// Becomes the payment's id once confirmed.
    let id: UUID
    var amount: Money
    var merchant: String
    var source: Source
    var suggestedCategory: SpendCategory
    var suggestedCardID: Card.ID
    var date: Date
    var isMaybeDuplicate: Bool
    /// True when multiple accounts matched the currency and the user must pick one explicitly.
    var needsCardSelection: Bool? = nil
    var bankAlertEvidence: BankAlertEvidence? = nil

    init(
        id: UUID = UUID(),
        amount: Money,
        merchant: String,
        source: Source,
        suggestedCategory: SpendCategory,
        suggestedCardID: Card.ID,
        date: Date,
        isMaybeDuplicate: Bool = false,
        needsCardSelection: Bool? = nil,
        bankAlertEvidence: BankAlertEvidence? = nil
    ) {
        self.id = id
        self.amount = amount
        self.merchant = merchant
        self.source = source
        self.suggestedCategory = suggestedCategory
        self.suggestedCardID = suggestedCardID
        self.date = date
        self.isMaybeDuplicate = isMaybeDuplicate
        self.needsCardSelection = needsCardSelection
        self.bankAlertEvidence = bankAlertEvidence
    }

    var asPayment: Payment {
        var payment = Payment(id: id, amount: amount, category: suggestedCategory, cardID: suggestedCardID, note: merchant, date: date)
        payment.bankAlertEvidence = bankAlertEvidence
        return payment
    }
}

/// Presentation-only partition. Bulk eligibility comes from the same store
/// policy used at commit time; this model never promotes an unreviewed item.
struct CheckReviewGroups {
    let accountReview: [CheckItem]
    let individualReview: [CheckItem]
    let ready: [CheckItem]

    init(items: [CheckItem], accountReviewIDs: Set<UUID>, bulkConfirmableIDs: Set<UUID>) {
        accountReview = items.filter { accountReviewIDs.contains($0.id) }
        individualReview = items.filter {
            !accountReviewIDs.contains($0.id) && !bulkConfirmableIDs.contains($0.id)
        }
        ready = items.filter {
            !accountReviewIDs.contains($0.id) && bulkConfirmableIDs.contains($0.id)
        }
    }
}
