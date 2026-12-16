import Foundation

enum LegalLinks {
    static let terms = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/") ?? URL.homeDirectory
    // Public site content is committed; enable GitHub Pages and verify HTTPS before submission.
    static let productionDomain = "dantopspin.github.io"
    static let privacy = URL(string: "https://\(productionDomain)/koppi-legal/privacy.html") ?? URL.homeDirectory
    static let support = URL(string: "https://\(productionDomain)/koppi-legal/support.html") ?? URL.homeDirectory
    static let supportEmail = URL(string: "mailto:3762663087@qq.com") ?? URL.homeDirectory

    static var writeReview: URL? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "AppStoreID") as? String,
              !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return URL(string: "https://apps.apple.com/app/id\(id)?action=write-review")
    }
}
