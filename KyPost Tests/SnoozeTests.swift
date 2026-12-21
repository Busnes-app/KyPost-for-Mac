//
//  SnoozeTests.swift
//  KyPost Tests
//
//  Snoozing mail against KyPost-Server's `snooze` inbox action and
//  `GET /api/snoozes`: the wake-time presets, the request the relay reads,
//  the repository's gate, and the list's Undo, Unsnooze and Snoozed folder.
//

import Foundation
import Testing
@testable import KyPost

private let relayURL = "https://relay.example.com"
private let relayAuth = RelayAuth(deviceId: "u1", deviceSecret: "h1")

private func calendar(_ zone: String = "Europe/Berlin") -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    calendar.locale = Locale(identifier: "en_US_POSIX")
    return calendar
}

private func date(
    _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0,
    in calendar: Calendar
) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

@MainActor
private func eventually(timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private func ids(_ emails: [Email]) -> [String] { emails.map(\.serverId) }

// MARK: - Presets

@Suite struct SnoozePresetTests {
    @Test func aWeekdayMorningOffersAllThreeOnTheHour() {
        let cal = calendar()
        // Wednesday 23 December 2026, 10:20.
        let now = date(2026, 12, 23, 10, 20, in: cal)
        let presets = Snooze.presets(now: now, calendar: cal)
        #expect(presets.map(\.kind) == [.laterToday, .tomorrowMorning, .nextWeek])
        #expect(presets[0].at == date(2026, 12, 23, 13, in: cal))
        #expect(presets[1].at == date(2026, 12, 24, 8, in: cal))
        // The next Monday.
        #expect(presets[2].at == date(2026, 12, 28, 8, in: cal))
    }

    @Test func laterTodayIsDroppedOnceItWouldLandAt21OrLater() {
        let cal = calendar()
        #expect(Snooze.presets(now: date(2026, 12, 23, 17, 59, in: cal), calendar: cal).first?.kind == .laterToday)
        let evening = Snooze.presets(now: date(2026, 12, 23, 18, 0, in: cal), calendar: cal)
        #expect(evening.map(\.kind) == [.tomorrowMorning, .nextWeek])
        // Late at night three hours on is tomorrow, which is not "today".
        let night = Snooze.presets(now: date(2026, 12, 23, 23, 30, in: cal), calendar: cal)
        #expect(night.map(\.kind) == [.tomorrowMorning, .nextWeek])
    }

    @Test func onAMondayNextWeekIsAFullWeekOn() {
        let cal = calendar()
        // Monday 21 December 2026.
        let presets = Snooze.presets(now: date(2026, 12, 21, 9, in: cal), calendar: cal)
        #expect(presets.last?.kind == .nextWeek)
        #expect(presets.last?.at == date(2026, 12, 28, 8, in: cal))
    }

    @Test func onASundayNextWeekIsTomorrowMorningSoItIsOfferedOnce() {
        let cal = calendar()
        // Sunday 27 December 2026: next Monday 08:00 is also tomorrow 08:00.
        let presets = Snooze.presets(now: date(2026, 12, 27, 9, in: cal), calendar: cal)
        #expect(presets.map(\.kind) == [.laterToday, .tomorrowMorning])
        #expect(presets.last?.at == date(2026, 12, 28, 8, in: cal))
    }

    @Test func tomorrowMorningIsWallClockEightAcrossADaylightSavingChange() {
        let cal = calendar()
        // Saturday 28 March 2026; Berlin springs forward on the 29th.
        let presets = Snooze.presets(now: date(2026, 3, 28, 22, in: cal), calendar: cal)
        let tomorrow = try! #require(presets.first { $0.kind == .tomorrowMorning })
        #expect(cal.component(.hour, from: tomorrow.at) == 8)
        #expect(cal.component(.day, from: tomorrow.at) == 29)
    }

    @Test func presetsFollowTheCalendarsZone() {
        // The same instant is morning in Berlin and the small hours in LA.
        let instant = date(2026, 12, 23, 10, 20, in: calendar())
        let la = calendar("America/Los_Angeles")
        let presets = Snooze.presets(now: instant, calendar: la)
        // 01:20 in LA: later today is 04:00 LA, tomorrow is the 24th 08:00 LA.
        #expect(presets.first?.at == date(2026, 12, 23, 4, in: la))
        #expect(presets.first { $0.kind == .tomorrowMorning }?.at == date(2026, 12, 24, 8, in: la))
    }

    @Test func theAcceptedWindowIsAMinuteToAYear() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(!Snooze.isAllowed(now, now: now))
        #expect(!Snooze.isAllowed(now.addingTimeInterval(59), now: now))
        #expect(Snooze.isAllowed(now.addingTimeInterval(60), now: now))
        #expect(Snooze.isAllowed(now.addingTimeInterval(365 * 86_400), now: now))
        #expect(!Snooze.isAllowed(now.addingTimeInterval(365 * 86_400 + 1), now: now))
        #expect(!Snooze.isAllowed(now.addingTimeInterval(-3600), now: now))
    }

    @Test func wakeAtIsWholeSecondUtcRfc3339() {
        let at = Date(timeIntervalSince1970: 1_790_000_000.75)
        #expect(Snooze.wakeAtString(at) == "2026-09-21T14:13:20Z")
    }

    @Test func onlyTheServersExactFolderIsSnoozed() {
        #expect(Snooze.isSnoozedFolder("Snoozed"))
        #expect(!Snooze.isSnoozedFolder("snoozed"))
        #expect(!Snooze.isSnoozedFolder("INBOX/Snoozed"))
    }

    @Test func snoozedIsNeverAMoveTarget() {
        let targets = InboxRules.moveTargets(
            current: "INBOX", inboxChildren: [], topLevel: ["Snoozed", "Work"], archiveChildren: []
        )
        #expect(targets == ["Work"])
        let fromSnoozed = InboxRules.moveTargets(
            current: "Snoozed", inboxChildren: [], topLevel: ["Snoozed", "Work"], archiveChildren: []
        )
        #expect(fromSnoozed == ["INBOX", "Work"])
    }
}

// MARK: - Request building

@Suite struct SnoozeRequestTests {
    @Test func snoozePostsTheBulkActionWithWakeAt() async throws {
        let body = Box("")
        let client = stubClient(json: #"{"ok":true,"processed":2,"failed":[]}"#) { request in
            #expect(request.url!.absoluteString == "\(relayURL)/api/inbox/actions")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "X-Kypost-Device-Id") == "u1")
            #expect(request.value(forHTTPHeaderField: "X-Kypost-Device-Secret") == "h1")
            body.value = request.httpBody.flatMap { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        let source = RelayMailSource(httpClient: client, serverUrl: relayURL, auth: relayAuth)
        let report = try await source.snooze(
            messageIds: ["e-1", "e-2"], mailbox: "INBOX",
            wakeAt: Date(timeIntervalSince1970: 1_790_000_000.4)
        )
        #expect(report.processed == 2)
        let json = try #require(
            try JSONSerialization.jsonObject(with: Data(body.value.utf8)) as? [String: Any]
        )
        #expect(json["action"] as? String == "snooze")
        #expect(json["messageIds"] as? [String] == ["e-1", "e-2"])
        #expect(json["mailbox"] as? String == "INBOX")
        #expect(json["wakeAt"] as? String == "2026-09-21T14:13:20Z")
        #expect(json["targetMailbox"] == nil)
    }

    @Test func otherVerbsCarryNoWakeAt() throws {
        let move = RelayActionRequest(action: "move", messageIds: ["1"], mailbox: "INBOX", targetMailbox: "Work")
        let text = String(decoding: try JSONEncoder().encode(move), as: UTF8.self)
        #expect(!text.contains("wakeAt"))
        #expect(text.contains(#""targetMailbox":"Work""#))
    }

    @Test func listSnoozesReadsRowsAndSkipsUnreadableOnes() async throws {
        let json = #"""
        {"snoozes":[
          {"messageId":"41","wakeAt":"2026-12-24T07:00:00Z"},
          {"messageId":"42","wakeAt":"2026-12-24T07:00:00.500Z"},
          {"messageId":"","wakeAt":"2026-12-24T07:00:00Z"},
          {"messageId":"43","wakeAt":"tomorrow"},
          {"messageId":"44"}
        ]}
        """#
        let client = stubClient(json: json) { request in
            #expect(request.url!.absoluteString == "\(relayURL)/api/snoozes")
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "X-Kypost-Device-Id") == "u1")
        }
        let rows = try await RelayMailSource(httpClient: client, serverUrl: relayURL, auth: relayAuth).listSnoozes()
        #expect(rows.map(\.messageId) == ["41", "42"])
        #expect(rows[0].wakeAt == Date(timeIntervalSince1970: 1_798_095_600))
    }

    @Test func anEmptyOrMissingListIsNoRows() async throws {
        let client = stubClient(json: #"{"ok":true}"#)
        let rows = try await RelayMailSource(httpClient: client, serverUrl: relayURL, auth: relayAuth).listSnoozes()
        #expect(rows.isEmpty)
    }
}

// MARK: - Repository gate

@Suite struct SnoozeRepositoryTests {
    @MainActor
    private func makeRepository(
        relay: FakeInboxRelay, rows: [String], folder: String = "INBOX"
    ) async throws -> (MailRepository, EmailDAO) {
        let db = try AppDatabase(inMemory: true)
        let dao = EmailDAO(modelContainer: db.container)
        try await dao.replaceFolderSnapshot(folder: folder, emails: rows.map {
            Email(serverId: $0, folder: folder, senderName: "", senderEmail: "", subject: "", body: "",
                  keywords: [], receivedAt: Date(), read: false, starred: false)
        })
        return (MailRepository(securePairingStore: try makePairedStore(), emailDAO: dao, httpClient: relay.client), dao)
    }

    @Test @MainActor func aConfirmedSnoozeDropsTheCachedRow() async throws {
        let relay = FakeInboxRelay()
        let (repository, dao) = try await makeRepository(relay: relay, rows: ["1", "2"])
        let now = Date()

        let result = await repository.applyAction(
            .snooze, messageIds: ["1"], from: "INBOX", wakeAt: now.addingTimeInterval(3600), now: now
        )
        #expect(result == MailActionResult(confirmedIds: ["1"]))
        let body = try #require(relay.actions.value.first)
        #expect(body["action"] as? String == "snooze")
        #expect(body["wakeAt"] as? String == Snooze.wakeAtString(now.addingTimeInterval(3600)))
        #expect(ids(try await dao.getFolder(folder: "INBOX", limit: 10)) == ["2"])
    }

    @Test @MainActor func aSnoozeWithoutAUsableTimeIsRefusedWithoutARequest() async throws {
        let relay = FakeInboxRelay()
        let (repository, dao) = try await makeRepository(relay: relay, rows: ["1"])
        let now = Date()

        for wakeAt in [nil, now, now.addingTimeInterval(366 * 86_400)] as [Date?] {
            let result = await repository.applyAction(.snooze, messageIds: ["1"], from: "INBOX", wakeAt: wakeAt, now: now)
            #expect(result.confirmedIds.isEmpty)
            #expect(result.failureMessage == "Choose a time between a minute and a year from now.")
        }
        #expect(relay.actionCount == 0)
        #expect(try await dao.getFolder(folder: "INBOX", limit: 10).count == 1)
    }

    @Test @MainActor func snoozingInsideSnoozedIsRefusedAndTheRowStays() async throws {
        let relay = FakeInboxRelay()
        let (repository, dao) = try await makeRepository(relay: relay, rows: ["9"], folder: Snooze.folder)
        let now = Date()

        let result = await repository.applyAction(
            .snooze, messageIds: ["9"], from: Snooze.folder, wakeAt: now.addingTimeInterval(3600), now: now
        )
        #expect(result.confirmedIds.isEmpty)
        #expect(relay.actionCount == 0)
        #expect(try await dao.getFolder(folder: Snooze.folder, limit: 10).count == 1)
    }
}

// MARK: - The list

@Suite struct SnoozeListTests {
    @MainActor
    private func makeInbox(relay: FakeInboxRelay, undoWindow: Duration = .milliseconds(150)) throws -> InboxViewModel {
        let db = try AppDatabase(inMemory: true)
        let repository = MailRepository(
            securePairingStore: try makePairedStore(),
            emailDAO: EmailDAO(modelContainer: db.container),
            httpClient: relay.client
        )
        return InboxViewModel(
            mailRepository: repository,
            keywordRepository: KeywordRepository(
                settingsStore: KeywordSettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
            ),
            undoWindow: undoWindow
        )
    }

    @Test @MainActor func aSnoozeIsHeldForUndoThenSentWithItsWakeTime() async throws {
        let relay = FakeInboxRelay()
        relay.mailboxes.value = ["INBOX": ["1", "2"]]
        let viewModel = try makeInbox(relay: relay, undoWindow: .milliseconds(300))
        await viewModel.load()
        let wakeAt = Date().addingTimeInterval(7200)

        viewModel.snooze(serverIds: ["1"], until: wakeAt)
        #expect(ids(viewModel.filteredEmails) == ["2"])
        #expect(viewModel.undoMessage == "Snooze: 1 message")
        #expect(relay.actionCount == 0)

        #expect(await eventually { relay.actionCount == 1 })
        let body = try #require(relay.actions.value.first)
        #expect(body["action"] as? String == "snooze")
        #expect(body["mailbox"] as? String == "INBOX")
        #expect(body["wakeAt"] as? String == Snooze.wakeAtString(wakeAt))
        #expect(await eventually { viewModel.emails.count == 1 })
    }

    @Test @MainActor func undoTakesASnoozeBackUnsent() async throws {
        let relay = FakeInboxRelay()
        relay.mailboxes.value = ["INBOX": ["1"]]
        let viewModel = try makeInbox(relay: relay, undoWindow: .milliseconds(100))
        await viewModel.load()

        viewModel.snooze(serverIds: ["1"], until: Date().addingTimeInterval(7200))
        viewModel.undoHeldActions()
        try await Task.sleep(for: .milliseconds(250))
        #expect(relay.actionCount == 0)
        #expect(ids(viewModel.filteredEmails) == ["1"])
    }

    @Test @MainActor func aPastTimeIsNotHeldAndSaysWhy() async throws {
        let relay = FakeInboxRelay()
        relay.mailboxes.value = ["INBOX": ["1"]]
        let viewModel = try makeInbox(relay: relay)
        await viewModel.load()

        viewModel.snooze(serverIds: ["1"], until: Date().addingTimeInterval(-60))
        #expect(viewModel.undoMessage == nil)
        #expect(viewModel.notice == "Choose a time between a minute and a year from now.")
        #expect(ids(viewModel.filteredEmails) == ["1"])
    }

    @Test @MainActor func theSnoozedFolderShowsWakeTimesAndOffersUnsnooze() async throws {
        let relay = FakeInboxRelay()
        relay.mailboxes.value = ["INBOX": ["1"], "Snoozed": ["7", "8"]]
        relay.snoozes.value = #"{"snoozes":[{"messageId":"7","wakeAt":"2026-12-24T07:00:00Z"}]}"#
        let viewModel = try makeInbox(relay: relay)
        await viewModel.load()
        #expect(viewModel.snoozeTimes.isEmpty)
        #expect(relay.snoozeRequests.value == 0)

        await viewModel.selectFolder(Snooze.folder)
        #expect(viewModel.isSnoozedFolder)
        #expect(viewModel.hasSnoozedFolder)
        #expect(viewModel.snoozeTimes == ["7": Date(timeIntervalSince1970: 1_798_095_600)])

        // Snoozing again here would only move the wake time: not held.
        viewModel.snooze(serverIds: ["7"], until: Date().addingTimeInterval(3600))
        #expect(viewModel.undoMessage == nil)

        viewModel.unsnooze(serverIds: ["7"])
        #expect(viewModel.undoMessage == "Unsnooze: 1 message")
        #expect(ids(viewModel.filteredEmails) == ["8"])
        #expect(await eventually { relay.actionCount == 1 })
        let body = try #require(relay.actions.value.first)
        #expect(body["action"] as? String == "move")
        #expect(body["mailbox"] as? String == "Snoozed")
        #expect(body["targetMailbox"] as? String == "INBOX")

        // Leaving the folder forgets its wake times.
        await viewModel.selectFolder(StandardFolder.inbox)
        #expect(viewModel.snoozeTimes.isEmpty)
    }

    @Test @MainActor func unsnoozeOutsideSnoozedDoesNothing() async throws {
        let relay = FakeInboxRelay()
        relay.mailboxes.value = ["INBOX": ["1"]]
        let viewModel = try makeInbox(relay: relay)
        await viewModel.load()

        viewModel.unsnooze(serverIds: ["1"])
        #expect(viewModel.undoMessage == nil)
        #expect(ids(viewModel.filteredEmails) == ["1"])
    }

    @Test @MainActor func aMoveIntoSnoozedIsIgnored() async throws {
        let relay = FakeInboxRelay()
        relay.mailboxes.value = ["INBOX": ["1"]]
        let viewModel = try makeInbox(relay: relay)
        await viewModel.load()

        viewModel.move(serverIds: ["1"], to: Snooze.folder)
        #expect(viewModel.undoMessage == nil)
    }

    @Test @MainActor func theFirstSnoozeRevealsTheSnoozedFolder() async throws {
        let relay = FakeInboxRelay()
        relay.mailboxes.value = ["INBOX": ["1"]]
        let viewModel = try makeInbox(relay: relay)
        await viewModel.load()
        await viewModel.loadSubfolders()
        #expect(!viewModel.hasSnoozedFolder)

        // The server creates it on the first snooze.
        relay.folders.value = ["": ["INBOX", "Snoozed"]]
        let email = try #require(viewModel.emails.first)
        let failure = await viewModel.performNow(.snooze, on: email, wakeAt: Date().addingTimeInterval(3600))
        #expect(failure == nil)
        #expect(viewModel.hasSnoozedFolder)
        #expect(viewModel.filteredEmails.isEmpty)
    }

    @Test func theUndoBarNamesUnsnooze() {
        var pending = PendingMailActions()
        pending.hold(HeldMailAction(action: .move, serverIds: ["1", "2"], folder: "Snoozed", target: "INBOX"))
        #expect(pending.summary == "Unsnooze: 2 messages")
        var other = PendingMailActions()
        other.hold(HeldMailAction(action: .move, serverIds: ["1"], folder: "Snoozed", target: "Work"))
        #expect(other.summary == "Move: 1 message")
    }
}

// MARK: - Message menu

@Suite struct SnoozeMessageCommandTests {
    @Test func theListsSnoozeWinsAndLockingDisablesIt() {
        let calls = Box<[String]>([])
        let list = MessageCommands(snooze: { calls.mutate { $0.append("list") } })
        let reader = MessageCommands(
            snooze: { calls.mutate { $0.append("reader") } },
            unsnooze: { calls.mutate { $0.append("reader-unsnooze") } }
        )
        let resolved = MessageCommands.resolve(reader: reader, list: list, isLocked: false, isPaired: true)
        resolved.snooze?()
        resolved.unsnooze?()
        #expect(calls.value == ["list", "reader-unsnooze"])

        let locked = MessageCommands.resolve(reader: reader, list: list, isLocked: true, isPaired: true)
        #expect(locked.snooze == nil)
        #expect(locked.unsnooze == nil)
    }
}
