@preconcurrency import CloudKit
import Foundation
import Network
import UIKit

/// Explicitly owned by the opted-in Family lifecycle (future app integration).
/// No monitor, observer, or request runs merely by loading this file.
@MainActor
final class FamilySyncSignals {
    private let driver: FamilyAutomaticSync
    private var monitor: NWPathMonitor?
    private var observers: [NSObjectProtocol] = []
    private var ended = false

    init(driver: FamilyAutomaticSync) { self.driver = driver }

    func start() {
        guard monitor == nil, !ended else { return }
        let driver = self.driver
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let available = path.status == .satisfied
            Task { await driver.connectivityChanged(available) }
        }
        monitor.start(queue: DispatchQueue(label: "KoppiFamilyConnectivity"))
        self.monitor = monitor
        observers.append(NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { _ in
            Task { await driver.accountChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
            Task { await driver.request(.foreground) }
        })
        Task { await driver.request(.foreground) }
    }

    /// Call from the app's CloudKit notification route after parsing native
    /// notification metadata, not from CKSyncEngineDelegate.
    func cloudPush(userInfo: [AnyHashable: Any]) {
        guard monitor != nil,
              let notification = CKNotification(fromRemoteNotificationDictionary: userInfo),
              let id = notification.subscriptionID,
              ["KoppiFamily-v1-ownerPrivate", "KoppiFamily-v1-participantShared"].contains(id) else { return }
        let driver = self.driver
        Task { await driver.request(.cloudPush) }
    }

    func localMutationCommitted() {
        guard monitor != nil else { return }
        let driver = self.driver
        Task { await driver.request(.localMutation) }
    }

    /// Root may stop observers first, then await its model's single shutdown task.
    func stop(closeSession: Bool = true) {
        ended = true
        monitor?.cancel()
        monitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if closeSession {
            let driver = self.driver
            Task { await driver.accountChanged() }
        }
    }
}
