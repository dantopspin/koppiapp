import Foundation
import Testing
@testable import MoneyApp

@MainActor
struct ChartInteractionTests {
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 0)!
        return result
    }

    @Test func weightedSelectionAndLegendToggle() {
        let slices: [ChartsModel.Slice] = [
            .init(category: .groceries, total: 100),
            .init(category: .other, total: 0),
            .init(category: .transport, total: 200)
        ]
        var state = ChartInteraction()
        state.scrub(angle: 0, in: slices)
        #expect(state.selectedCategory == .groceries)
        state.scrub(angle: 99, in: slices)
        #expect(state.selectedCategory == .groceries)
        state.scrub(angle: 100, in: slices)
        #expect(state.selectedCategory == .transport)
        for angle in [nil, -1, 300] as [Int?] {
            state.scrub(angle: angle, in: slices)
            #expect(state.selectedCategory == .transport)
        }
        state.toggle(.transport, in: slices)
        #expect(state.selectedCategory == nil)
        state.toggle(.groceries, in: slices)
        state.reconcile(slices: [])
        #expect(state.selectedCategory == nil)
    }

    @Test func periodChangesClearSelectionAndRespectBounds() {
        let start = Date(timeIntervalSince1970: 86_400)
        let slices: [ChartsModel.Slice] = [.init(category: .groceries, total: 100)]
        var state = ChartInteraction()
        let movedLaterAtZero = state.later()
        #expect(!movedLaterAtZero)
        let movedEarlierAtStart = state.earlier(before: start, earliestPayment: start)
        #expect(!movedEarlierAtStart)
        state.toggle(.groceries, in: slices)
        let movedEarlier = state.earlier(before: start, earliestPayment: start.addingTimeInterval(-1))
        #expect(movedEarlier)
        #expect(state.offset == -1)
        #expect(state.selectedCategory == nil)
        let movedLater = state.later()
        #expect(movedLater)
        #expect(state.offset == 0)
        state.setRange(.init(start: start, end: start))
        let movedEarlierWithRange = state.earlier(before: start, earliestPayment: start.addingTimeInterval(-1))
        #expect(!movedEarlierWithRange)
        state.setRange(nil)
        #expect(state.customRange == nil)
    }

    @Test func dailySelectionUsesRecordedDatesOnly() {
        let start = Date(timeIntervalSince1970: 86_400)
        let last = start.addingTimeInterval(3 * 86_400)
        let days: [ChartsModel.DayTotal] = [.init(day: start, total: 5), .init(day: last, total: 10)]
        #expect(ChartInteraction.selectedTotal(start.addingTimeInterval(60), in: days, calendar: calendar)?.total == 5)
        #expect(ChartInteraction.selectedTotal(start.addingTimeInterval(86_400), in: days, calendar: calendar) == nil)
        #expect(ChartInteraction.adjacentDay(nil, in: days, step: 1, calendar: calendar) == start)
        #expect(ChartInteraction.adjacentDay(start, in: days, step: 1, calendar: calendar) == last)
        #expect(ChartInteraction.adjacentDay(last, in: days, step: 1, calendar: calendar) == last)
        #expect(ChartInteraction.adjacentDay(nil, in: [], step: 1, calendar: calendar) == nil)
    }

    @Test func revealProgressSurvivesDatasetChangesAndReduceMotion() async {
        var progress = ChartRevealProgress(maxGroups: 7)
        #expect(!progress.isRisen(index: 0, count: 2, reduceMotion: false))
        progress.advance()
        #expect(progress.isRisen(index: 0, count: 2, reduceMotion: false))
        #expect(!progress.isRisen(index: 1, count: 2, reduceMotion: false))
        #expect(progress.isRisen(index: 6, count: 7, reduceMotion: true))
        var shown: [Int] = []
        await ChartRevealProgress.rise(from: 1, maxGroups: 3, reduceMotion: false, pause: {}, show: { shown.append($0) })
        #expect(shown == [2, 3])
        shown.removeAll()
        await ChartRevealProgress.rise(from: 1, maxGroups: 7, reduceMotion: true, pause: {}, show: { shown.append($0) })
        #expect(shown == [7])
        shown.removeAll()
        await ChartRevealProgress.rise(from: 1, maxGroups: 7, reduceMotion: false, pause: { throw CancellationError() }, show: { shown.append($0) })
        #expect(shown.isEmpty)
        progress.finish()
        #expect(progress.isRisen(index: 99, count: 100, reduceMotion: false))
        #expect(ChartRevealProgress.group(of: Int.max - 1, count: Int.max, maxGroups: Int.max) == Int.max - 1)
    }
}
