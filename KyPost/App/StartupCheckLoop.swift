//
//  StartupCheckLoop.swift
//  KyPost
//
//  Repeats the startup check while the Keychain does not answer. Only while the
//  person is looking at the app, and after a few failures the window says so.
//

import Foundation
import Observation

@Observable
@MainActor
final class StartupCheckLoop {
    /// About ten seconds.
    static let failuresBeforeSayingSo = 5
    static let interval: TimeInterval = 2

    /// The window says that the check does not get an answer and offers "Try again".
    private(set) var isStuck = false

    /// Asks once; true when the check has settled.
    @ObservationIgnored private let check: () async -> Bool
    @ObservationIgnored private let isActive: () -> Bool
    @ObservationIgnored private let sleep: (TimeInterval) async throws -> Void
    @ObservationIgnored private let onSettled: () -> Void
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var pause: Task<Void, Never>?

    init(
        check: @escaping () async -> Bool,
        isActive: @escaping () -> Bool,
        sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        onSettled: @escaping () -> Void
    ) {
        self.check = check
        self.isActive = isActive
        self.sleep = sleep
        self.onSettled = onSettled
    }

    /// At launch, on activation and for "Try again". A loop already waiting asks at once.
    func run() {
        pause?.cancel()
        guard !isRunning else { return }
        isRunning = true
        Task {
            while await !check() {
                failures += 1
                isStuck = failures >= Self.failuresBeforeSayingSo
                let pause = Task { [sleep] in _ = try? await sleep(Self.interval) }
                self.pause = pause
                await pause.value
                // Activation starts it again.
                guard isActive() else { return isRunning = false }
            }
            isRunning = false
            isStuck = false
            failures = 0
            onSettled()
        }
    }
}
