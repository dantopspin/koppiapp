import Foundation
import Observation
import CoreTransferable
import UniformTypeIdentifiers

/// Root-owned Personal-only export boundary. Construct for one unlocked
/// Settings presentation; do not reuse after lock, privacy, or space switch.
/// No data snapshot is retained in ShareLink. The provider builds on demand.
@MainActor @Observable
final class PersonalPDFExportSession {
    struct Options: Sendable {
        let range: HistoryDateRange
        let includeNotes: Bool
        let locale: Locale
    }

    @ObservationIgnored private let store: MoneyStore
    @ObservationIgnored private let lock: AppLock
    @ObservationIgnored private let personalIsVisible: @MainActor () -> Bool
    @ObservationIgnored private let writer = PersonalReportPDFWriter()
    @ObservationIgnored private let generation: UUID
    @ObservationIgnored private var job: Task<URL, Error>?
    @ObservationIgnored private var issued: Set<URL> = []

    private(set) var active = true
    private(set) var busy = false
    private(set) var feedback: PersonalReportError?

    /// The closure MUST be supplied by the actual root and check current
    /// Personal selection, setup/readiness, active scene and privacy-eye.
    /// The default fails closed if somebody attempts an unconfigured mount.
    init(store: MoneyStore, lock: AppLock, personalIsVisible: @escaping @MainActor () -> Bool = { false }) {
        self.store = store
        self.lock = lock
        self.personalIsVisible = personalIsVisible
        generation = store.ledgerGeneration
    }

    private var permitted: Bool {
        active && personalIsVisible() && lock.onboardingFinished && lock.isForeground &&
        !lock.isLocked && !lock.isBusy && !store.isWriteBlocked && store.loadFailure == nil &&
        store.writer === SnapshotWriter.shared && !store.sharing.isActive &&
        store.ledgerGeneration == generation
    }

    var canExport: Bool { permitted && !busy }

    func export(_ options: Options) async throws -> URL {
        guard canExport, !Task.isCancelled else {
            feedback = .unavailable
            throw PersonalReportError.unavailable
        }
        busy = true
        feedback = nil
        defer { busy = false; job = nil }

        let revision = store.persistenceRevision
        let now = Date.now
        let calendar = store.calendar
        do {
            let range = try PersonalReportData.Range(options.range, now: now, calendar: calendar)
            var budget: PersonalReportData.Budget?
            // Only the existing model's exact, reliable CURRENT cycle is
            // meaningful for this report. Never replace unknown FX with zero.
            if store.hasActivatedBudget, calendar.isDate(now, inSameDayAs: store.now),
               now >= store.plan.start, now < store.plan.end,
               let current = try? PersonalReportData.Range(.currentCycle(plan: store.plan, today: now, calendar: calendar),
                                                          now: now, calendar: calendar),
               current == range {
                let model = store.chartsModel(offset: 0, customRange: nil)
                if let utilization = model.utilization, let limit = model.cycleLimit, !model.hasOverflowedTotals, model.unvaluedCount == 0 {
                    budget = PersonalReportData.Budget(range: range, currencyCode: store.currencyCode, limit: limit,
                                                       spent: utilization.spent, reserved: utilization.reserved)
                }
            }
            guard permitted, store.persistenceRevision == revision else { throw PersonalReportError.stale }
            let source = PersonalReportSource(payments: store.payments, cards: store.cards,
                customCategories: store.customCategories, range: options.range, now: now, calendar: calendar,
                locale: options.locale, includeNotes: options.includeNotes, budget: budget)
            let writer = self.writer
            let task = Task { try await writer.buildAndWrite(source) }
            job = task
            let url = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            // If edited/replaced, changed space, locked or privacy hidden
            // during render, remove the file; do not export a stale snapshot.
            guard permitted, store.persistenceRevision == revision, !Task.isCancelled else {
                await writer.discard(url)
                throw PersonalReportError.stale
            }
            issued.insert(url)
            return url
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PersonalReportError {
            if active { feedback = error }
            throw error
        } catch {
            if active { feedback = .couldNotWrite }
            throw PersonalReportError.couldNotWrite
        }
    }

    /// The root must invoke on lock, privacy-eye, account/space change or
    /// terminal screen removal (after sharing finishes). A system copy
    /// already delivered outside Koppi cannot be recalled.
    func invalidate() {
        active = false
        feedback = nil
        job?.cancel()
        let files = issued
        issued.removeAll()
        let writer = self.writer
        Task {
            for url in files { await writer.discard(url) }
        }
    }
}

/// Existing ShareLink flow can use this instead of adding a custom share sheet.
/// Values contain only options and a live permission gate, not ledger data.
struct PersonalPDFFile: Transferable {
    let session: PersonalPDFExportSession
    let options: PersonalPDFExportSession.Options

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .pdf) { item in
            let url = try await item.session.export(item.options)
            return SentTransferredFile(url, allowAccessingOriginalFile: false)
        }
    }
}
