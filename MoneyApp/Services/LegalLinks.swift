import Foundation

enum LegalLinks {
    static let supportEmail = URL(string: "mailto:3762663087@qq.com") ?? URL.homeDirectory

    static var writeReview: URL? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "AppStoreID") as? String,
              !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return URL(string: "https://apps.apple.com/app/id\(id)?action=write-review")
    }
}
