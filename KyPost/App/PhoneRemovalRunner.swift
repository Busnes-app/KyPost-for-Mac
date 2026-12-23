//
//  PhoneRemovalRunner.swift
//  KyPost
//
//  When `PhoneRemoval` runs: once the startup check has settled, when the app
//  becomes active, when the network returns and when a wait ends. Not gated on
//  the app lock: an erased phone still has to tell the server.
//

import Foundation
import Network

@MainActor
enum PhoneRemovalRunner {
    private static var timer: Task<Void, Never>?
    private static var network: NWPathMonitor?
    private static var wasOnline = true

    static func kick(networkReturned: Bool = false) {
        guard AppEnvironment.shared.startupWipeVerdict != .pending, !SingletonGraph.shared.isDemo else { return }
        watchNetwork()
        Task {
            let removal = SingletonGraph.shared.phoneRemoval
            await removal.run(networkReturned: networkReturned)
            timer?.cancel()
            guard let next = removal.nextTry else { return }
            timer = Task {
                try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSinceNow)))
                if !Task.isCancelled { kick() }
            }
        }
    }

    private static func watchNetwork() {
        guard network == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            Task { @MainActor in
                defer { wasOnline = online }
                if online, !wasOnline { kick(networkReturned: true) }
            }
        }
        monitor.start(queue: .main)
        network = monitor
    }
}
