import Foundation

struct SetupStep: Identifiable {
    let title: LocalizedStringResource
    let isDone: Bool

    var id: String { title.key }
}
