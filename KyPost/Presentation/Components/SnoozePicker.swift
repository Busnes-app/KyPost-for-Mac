//
//  SnoozePicker.swift
//  KyPost
//
//  "Snooze until": the presets (`Snooze.presets`) and a date and time, as the
//  web app's SnoozeDialog and Android's pickWhen offer. The caller sends the
//  action; this only picks the moment.
//

import SwiftUI

/// Which messages a snooze sheet is for. A fresh id per request, so asking
/// again for the same rows presents a new sheet.
struct SnoozeRequest: Identifiable, Equatable {
    let id = UUID()
    var serverIds: [String]
}

struct SnoozePicker: View {
    @Environment(\.theme) private var theme

    /// Called with the chosen wake time; the sheet is then dismissed by the
    /// caller clearing its request.
    let onPick: (Date) -> Void
    let onCancel: () -> Void

    @State private var opened = Date.now
    @State private var custom = Date.now.addingTimeInterval(3600)
    @State private var outOfRange = false

    private var presets: [SnoozePreset] { Snooze.presets(now: opened) }

    private var customRange: ClosedRange<Date> {
        opened.addingTimeInterval(Snooze.minimumLead)...opened.addingTimeInterval(Snooze.maximumLead)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Snooze until")
                .font(AppFont.ui(17, weight: .semibold))
                .foregroundStyle(theme.inkStrong)
                .padding([.horizontal, .top], 20)
                .padding(.bottom, 12)
                .accessibilityAddTraits(.isHeader)

            ForEach(presets, id: \.kind) { preset in
                Button {
                    pick(preset.at)
                } label: {
                    HStack {
                        Text(preset.label)
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Text(Snooze.describe(preset.at, now: opened))
                            .foregroundStyle(theme.secondaryInk)
                    }
                    .font(AppFont.ui(15))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
                Rectangle().fill(theme.line).frame(height: 1)
                    .padding(.leading, 20)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Pick a date and time")
                    .font(AppFont.ui(13, weight: .medium))
                    .foregroundStyle(theme.secondaryInk)
                DatePicker(
                    "Pick a date and time",
                    selection: $custom,
                    in: customRange,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .labelsHidden()
                if outOfRange {
                    Text("Choose a time between a minute and a year from now.")
                        .font(AppFont.ui(12))
                        .foregroundStyle(theme.danger)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            Spacer(minLength: 16)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Snooze") { pick(custom) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
#if os(macOS)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
#else
        .presentationDetents([.medium, .large])
#endif
        .background(theme.bg)
    }

    /// Checked against the clock now, not when the sheet opened: a sheet left
    /// open can outlive its presets.
    private func pick(_ at: Date) {
        guard Snooze.isAllowed(at, now: .now) else {
            outOfRange = true
            opened = .now
            return
        }
        onPick(at)
    }
}
