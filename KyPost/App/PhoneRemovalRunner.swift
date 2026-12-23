//
//  PhoneRemovalRunner.swift
//  KyPost
//
//  When `PhoneRemoval` runs: once the startup check has settled, when the app
//  becomes active, and when the network returns. `PhoneRemoval` times
//  its own retries. Not gated on the app lock: an erased phone still has to tell
//  the server.
//

import Foundation
import Network

@MainActor
enum PhoneRemovalRunner {
    private static var network: NWPathMonitor?
    private static var wasOnline = true

    static func kick(networkReturned: Bool = false) {
        guard AppEnvironment.shared.startupWipeVerdict != .pending, !SingletonGraph.shared.isDemo else { return }
        watchNetwork()
        Task { await SingletonGraph.shared.phoneRemoval.run(networkReturned: networkReturned) }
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
