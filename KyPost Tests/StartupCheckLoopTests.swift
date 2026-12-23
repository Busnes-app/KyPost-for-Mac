//
//  StartupCheckLoopTests.swift
//  KyPost Tests
//
//  A startup check that gets no answer: repeated only in front, said after a few
//  failures, and taken up again by activation or "Try again".
//

import Foundation
import Testing
@testable import KyPost

@MainActor
@Suite struct StartupCheckLoopTests {
    private let asked = Box(0)
    private let settled = Box(0)
    private let answers = Box(false)
    private let active = Box(true)
    /// Waits that end at once; after these the loop stays in its pause until cancelled.
    private let quickWaits = Box(0)

    private func makeLoop() -> StartupCheckLoop {
        StartupCheckLoop(
            check: { [asked, answers] in asked.mutate { $0 += 1 }; return answers.value },
            isActive: { [active] in active.value },
            sleep: { [quickWaits] seconds in
                #expect(seconds == 2)
                guard quickWaits.value == 0 else { return quickWaits.mutate { $0 -= 1 } }
                try await Task.sleep(for: .seconds(60))
            },
            onSettled: { [settled] in settled.mutate { $0 += 1 } }
        )
    }

    private func wait(_ count: Int) async {
        for _ in 0..<500 where asked.value < count { try? await Task.sleep(for: .milliseconds(1)) }
        try? await Task.sleep(for: .milliseconds(10))
        #expect(asked.value == count)
    }

    @Test func itSaysSoAfterFiveFailuresAndTryAgainAsksAtOnce() async {
        let loop = makeLoop()
        quickWaits.value = 3
        loop.run()
        await wait(4)
        #expect(!loop.isStuck)
        loop.run()
        await wait(5)
        #expect(loop.isStuck && settled.value == 0)
        // Still trying by itself, and "Try again" does not wait for that.
        answers.value = true
        loop.run()
        await wait(6)
        #expect(!loop.isStuck && settled.value == 1)
    }

    @Test func itRestsInTheBackgroundAndGoesOnInFront() async {
        let loop = makeLoop()
        active.value = false
        quickWaits.value = 100
        loop.run()
        await wait(1)
        active.value = true
        quickWaits.value = 2
        loop.run()
        await wait(4)
        // Left during a pause: that one ends and no check follows.
        active.value = false
        loop.run()
        await wait(4)
        active.value = true
        answers.value = true
        loop.run()
        await wait(5)
        #expect(settled.value == 1)
    }

    @Test func callersAtOnceShareOneLoop() async {
        let loop = makeLoop()
        answers.value = true
        loop.run()
        loop.run()
        await wait(1)
        #expect(settled.value == 1)
    }
}
