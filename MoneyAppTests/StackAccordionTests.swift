import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct StackAccordionTests {
    @Test func boundedFanAndCompression() {
        let fan = CardStackLayout.accordion(offset: -100, interacting: true, peek: 56, count: 4)
        let far = CardStackLayout.accordion(offset: -100_000, interacting: true, peek: 56, count: 4)
        #expect(fan > 0 && far > fan && far * 3 <= 48)
        let tuck = CardStackLayout.accordion(offset: 100_000, interacting: true, peek: 56, count: 4)
        #expect(tuck < 0 && tuck >= -5)
        #expect(CardStackLayout.accordion(offset: 100, interacting: false, peek: 56, count: 4) == 0)
        #expect(CardStackLayout.accordion(offset: 0, interacting: true, peek: 56, count: 4) == 0)
    }

    @Test func aggregateNeverCoveredByCompression() {
        #expect(CardStackLayout.restTop(index: 1, hasAggregate: true, height: 196, peek: 56, spread: -5, aggregateGap: 8) == 204)
        #expect(CardStackLayout.restTop(index: 2, hasAggregate: true, height: 196, peek: 56, spread: -5, aggregateGap: 8) == 255)
    }
}
