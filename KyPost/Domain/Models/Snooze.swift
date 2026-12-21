//
//  Snooze.swift
//  KyPost
//
//  Snoozing mail (KyPost-Server `api/snooze.go`, `processor/snooze.go`): the
//  relay moves the message to its `Snoozed` folder and, at the wake time,
//  back to INBOX as unread with a push. The presets match the web app
//  (`frontend/src/lib/snooze.ts`) and Android (`WhenPicker.kt`).
//

import Foundation

/// A named wake time the snooze picker offers.
nonisolated struct SnoozePreset: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case laterToday
        case tomorrowMorning
        case nextWeek
    }

    var kind: Kind
    var at: Date

    var label: String {
        switch kind {
        case .laterToday: String(localized: "Later today")
        case .tomorrowMorning: String(localized: "Tomorrow morning")
        case .nextWeek: String(localized: "Next week")
        }
    }
}

nonisolated enum Snooze {
    /// The server's fixed folder (`adapters/imap/snooze.go` `SnoozedFolder`),
    /// created on the first snooze. Matched exactly, as the server does, so a
    /// user's own `INBOX/Snoozed` or `snoozed` stays an ordinary folder.
    static let folder = "Snoozed"

    /// The morning hour of "Tomorrow morning" and "Next week", local time.
    static let morningHour = 8
    /// "Later today" is not offered once it would land at or after this hour.
    static let eveningCutoffHour = 21

    /// Closest wake time the picker accepts. The server only needs "after
    /// now"; the margin absorbs the request's travel and clock skew.
    static let minimumLead: TimeInterval = 60
    /// Furthest wake time the picker accepts. The server allows 366 days;
    /// the day of margin absorbs clock skew (Android uses the same 365).
    static let maximumLead: TimeInterval = 365 * 24 * 3600

    static func isSnoozedFolder(_ path: String) -> Bool {
        path == folder
    }

    /// Later today (three hours on, on the hour, while that is before 21:00),
    /// tomorrow at 08:00, and next Monday at 08:00 (a full week on a Monday),
    /// all in `calendar`'s zone. Each is kept only inside the accepted window,
    /// and a preset equal to an earlier one is dropped.
    static func presets(now: Date, calendar: Calendar = .current) -> [SnoozePreset] {
        var out: [SnoozePreset] = []
        let today = calendar.startOfDay(for: now)

        if let threeOn = calendar.date(byAdding: .hour, value: 3, to: now),
           let later = calendar.dateInterval(of: .hour, for: threeOn)?.start,
           let cutoff = calendar.date(bySettingHour: eveningCutoffHour, minute: 0, second: 0, of: now),
           later < cutoff {
            out.append(SnoozePreset(kind: .laterToday, at: later))
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: today),
           let morning = calendar.date(bySettingHour: morningHour, minute: 0, second: 0, of: tomorrow) {
            out.append(SnoozePreset(kind: .tomorrowMorning, at: morning))
        }
        // Gregorian weekday: Sunday 1 … Saturday 7, Monday 2.
        let weekday = calendar.component(.weekday, from: now)
        let daysToMonday = (9 - weekday) % 7
        if let monday = calendar.date(byAdding: .day, value: daysToMonday == 0 ? 7 : daysToMonday, to: today),
           let morning = calendar.date(bySettingHour: morningHour, minute: 0, second: 0, of: monday) {
            out.append(SnoozePreset(kind: .nextWeek, at: morning))
        }

        var seen = Set<Date>()
        return out.filter { isAllowed($0.at, now: now) && seen.insert($0.at).inserted }
    }

    /// Whether `wakeAt` is one the picker may send, checked against the clock
    /// when it is sent, not when the picker opened.
    static func isAllowed(_ wakeAt: Date, now: Date) -> Bool {
        let lead = wakeAt.timeIntervalSince(now)
        return lead >= minimumLead && lead <= maximumLead
    }

    /// The relay's `wakeAt`: RFC 3339 in UTC, whole seconds
    /// (`api/snooze.go` `parseWakeAt` reads `time.RFC3339`).
    static func wakeAtString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    /// The picker's label for a preset's time: the time alone today, with
    /// the weekday otherwise ("Mon 08:00"), in the device's own format.
    static func describe(
        _ date: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        } else {
            formatter.setLocalizedDateFormatFromTemplate("EEE jmm")
        }
        return formatter.string(from: date)
    }

    /// A row's "Until …" chip in the Snoozed folder: the time alone today,
    /// otherwise a medium date and time.
    static func untilLabel(
        _ date: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.timeStyle = .short
        formatter.dateStyle = calendar.isDate(date, inSameDayAs: now) ? .none : .medium
        return String(localized: "Until \(formatter.string(from: date))")
    }
}

/// One row of `GET /api/snoozes`: a message in the Snoozed folder, by the
/// same reference the folder listing uses, and when it wakes.
nonisolated struct SnoozedMessage: Equatable, Sendable {
    var messageId: String
    var wakeAt: Date
}
