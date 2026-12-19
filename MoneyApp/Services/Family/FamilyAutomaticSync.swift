@preconcurrency import CloudKit
import Foundation

protocol FamilyAutomaticSyncSession: Sendable {
    func close() async
    func noteNetworkAvailability(_ available: Bool) async
    func registeredBindings() async -> [FamilyZoneBinding]
    func retryStore(for binding: FamilyZoneBinding) async throws -> FamilySyncScheduleStore
    func sync(binding: FamilyZoneBinding) async throws -> FamilyCloudSession.View
}

extension FamilyCloudSession: FamilyAutomaticSyncSession {}

/// Opt-in coordinator. All automatic triggers converge here, never inside
/// CKSyncEngineDelegate. Only registered, authorized Family spaces are
/// eligible. Financial queue and full remote reconciliation stay authoritative.
actor FamilyAutomaticSync {
    enum Trigger: Sendable, Equatable { case foreground, connectivity, localMutation, cloudPush, retryDeadline, manual, background }
    enum Status: Sendable, Equatable {
        case refreshing, current, waiting, needsAttention, reauthorizationRequired, revoked, accountClosed

        var isCritical: Bool {
            switch self {
            case .revoked, .reauthorizationRequired, .accountClosed: true
            case .refreshing, .current, .waiting, .needsAttention: false
            }
        }
    }

    struct Event: Sendable, Equatable {
        let binding: FamilyZoneBinding?
        let status: Status
    }

    nonisolated let events: AsyncStream<Event>
    private let eventHub: FamilySyncEventHub
    private let session: any FamilyAutomaticSyncSession
    private let debounceDuration: Duration
    private var online = false
    private var stopped = false
    private var closeTask: Task<Void, Never>?
    private var running = false
    private var queued: [Trigger] = []
    private var timer: Task<Void, Never>?
    private var debounce: Task<Void, Never>?

    init(session: any FamilyAutomaticSyncSession, debounceDuration: Duration = .milliseconds(500)) {
        self.session = session
        self.debounceDuration = debounceDuration
        let hub = FamilySyncEventHub()
        self.eventHub = hub
        self.events = hub.makeStream()
    }

    /// Account change stops this driver; do not rebind it to a new account.
    func accountChanged() async {
        if let closeTask { await closeTask.value; return }
        stopped = true
        timer?.cancel()
        debounce?.cancel()
        queued.removeAll()
        let session = self.session
        let task = Task { await session.close() }
        closeTask = task
        await task.value
        await eventHub.yield(Event(binding: nil, status: .accountClosed))
        await eventHub.finish()
    }

    func connectivityChanged(_ available: Bool) async {
        guard !stopped else { return }
        let restored = available && !online
        online = available
        if !available {
            timer?.cancel(); timer = nil
            debounce?.cancel(); debounce = nil
        }
        var notified = available
        await session.noteNetworkAvailability(notified)
        while !stopped && online != notified {
            notified = online
            await session.noteNetworkAvailability(notified)
        }
        guard !stopped, online else { return }
        if restored { request(.connectivity) }
    }

    /// Coalesce repeated local writes and push/foreground bursts.
    func request(_ trigger: Trigger) {
        guard !stopped else { return }
        if !queued.contains(trigger) { queued.append(trigger) }
        guard online, !running, debounce == nil else { return }
        let delay = debounceDuration
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            await self?.drain()
        }
    }

    /// Native background task can await one pass. No BGTask registration or
    /// production background capabilities are installed by this source.
    func backgroundPass() async {
        guard online, !stopped, !running else { return }
        if !queued.contains(.background) { queued.append(.background) }
        debounce?.cancel()
        debounce = nil
        await drain()
    }

    private func drain() async {
        debounce = nil
        guard !stopped, online, !running, !Task.isCancelled else { return }
        running = true
        timer?.cancel()
        var earliest: Date?
        let triggers = queued
        queued.removeAll()
        let bindings = await session.registeredBindings()
        for binding in bindings {
            guard !stopped, online, !Task.isCancelled else { break }
            do {
                let store = try await session.retryStore(for: binding)
                var schedule = try store.load()
                let now = Date()
                let explicit = triggers.contains(.manual)
                let authorization = triggers.contains(.foreground) || triggers.contains(.connectivity)
                let deadlineOnly = triggers.allSatisfy { $0 == .retryDeadline }
                if (!deadlineOnly || schedule.status != .idle),
                   schedule.due(at: now, explicitRetry: explicit, authorizationTrigger: authorization) {
                    await eventHub.yield(Event(binding: binding, status: .refreshing))
                    do {
                        let view = try await session.sync(binding: binding)
                        guard !stopped else { break }
                        schedule.succeeded(now: Date())
                        if view.ledger.checkpoint?.blocked != nil {
                            schedule.status = .needsAttention
                        } else if (view.ledger.checkpoint?.pendingCount ?? 0) > 0 {
                            // Newer local edits or viewer downgrade. No
                            // hot-loop; user/foreground trigger can refresh.
                            schedule.status = view.canWrite ? .retry : .needsAttention
                            if view.canWrite { schedule.nextAttempt = Date().addingTimeInterval(2) }
                        }
                    } catch is CancellationError {
                        // Frozen intent is still durable; next trigger recovers.
                        schedule.status = .retry
                        schedule.nextAttempt = Date().addingTimeInterval(2)
                    } catch {
                        schedule.failed(error, now: Date(), jitter: Double.random(in: 0...1))
                    }
                    try store.save(schedule)
                    guard !stopped else { break }
                }
                let status: Status
                switch schedule.status {
                case .idle: status = .current
                case .retry: status = .waiting
                case .needsAttention: status = .needsAttention
                case .authorizationRequired: status = .reauthorizationRequired
                case .revoked: status = .revoked
                }
                await eventHub.yield(Event(binding: binding, status: status))
                if let deadline = schedule.nextAttempt { earliest = min(earliest ?? deadline, deadline) }
            } catch {
                // Corrupt/unwritable scheduler state is visible; do not
                // clear queue evidence or evade an unknown retry deadline.
                await eventHub.yield(Event(binding: binding, status: .needsAttention))
            }
        }
        running = false
        guard !stopped, online else { return }
        if !queued.isEmpty { request(.retryDeadline); return }
        if let earliest {
            // Recheck durable due date after wake; an early wake never
            // violates a CloudKit retry-after deadline.
            let delay = max(0.5, min(3600, earliest.timeIntervalSinceNow))
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
                await self?.request(.retryDeadline)
            }
        }
    }
}

/// Priority-preserving event buffer for `FamilyAutomaticSync`: caps high-volume
/// informational status updates while guaranteeing critical auth/revocation
/// transitions (`.revoked`, `.reauthorizationRequired`, `.accountClosed`) are
/// never evicted under queue pressure.
actor FamilySyncEventHub {
    private let informationalCapacity: Int
    private var critical: [FamilyAutomaticSync.Event] = []
    private var informational: [FamilyAutomaticSync.Event] = []
    private var finished = false
    private var waiter: CheckedContinuation<FamilyAutomaticSync.Event?, Never>?

    init(informationalCapacity: Int = 64) {
        self.informationalCapacity = max(1, informationalCapacity)
    }

    nonisolated func makeStream() -> AsyncStream<FamilyAutomaticSync.Event> {
        AsyncStream {
            await self.next()
        }
    }

    func yield(_ event: FamilyAutomaticSync.Event) {
        guard !finished else { return }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: event)
            return
        }
        if event.status.isCritical {
            critical.append(event)
        } else {
            if informational.count >= informationalCapacity {
                informational.removeFirst(informational.count - informationalCapacity + 1)
            }
            informational.append(event)
        }
    }

    func finish() {
        finished = true
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: dequeueNext())
        }
    }

    func next() async -> FamilyAutomaticSync.Event? {
        if let event = dequeueNext() { return event }
        if finished { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let event = dequeueNext() {
                    continuation.resume(returning: event)
                } else if finished || Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter() }
        }
    }

    private func cancelWaiter() {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: nil)
        }
    }

    private func dequeueNext() -> FamilyAutomaticSync.Event? {
        if !critical.isEmpty { return critical.removeFirst() }
        if !informational.isEmpty { return informational.removeFirst() }
        return nil
    }
}
