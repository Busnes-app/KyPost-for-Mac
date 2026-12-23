//
//  SecurityWipeNoticeView.swift
//  KyPost
//
//  What the user is told after a security wipe, and the terminal screen for a
//  wipe that gave up.
//
//  The three states say three different things on purpose. "Everything has
//  been erased" is the one claim in this app that must never be made falsely,
//  and "it will be retried" must not be shown by the run that stopped
//  retrying — which is exactly when Android showed it.
//

import SwiftUI

/// Shown in place of the whole app when a wipe has stopped retrying with steps
/// still failing.
///
/// Blocking, not advisory. The state that reaches here is: a wipe ran because
/// this Mac was presumed to be in the wrong hands, it could not delete
/// everything, and it has given up. The pairing credential is often part of
/// what survives — so left merely warned, the app can still receive push,
/// still render sender and subject in a notification, and still approve an
/// account login. Every one of those is what the wipe existed to prevent.
struct ManualRecoveryView: View {
    @Environment(\.theme) private var theme

    let failedSteps: [String]
    /// Runs the wipe again as a new episode (`WipeStateStore.begin` gives an
    /// abandoned one a fresh budget). The only way out on macOS, where
    /// deleting the app leaves its container, and these markers, behind.
    let tryAgain: () async -> Void

    @State private var isRetrying = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 42))
                .foregroundStyle(theme.danger)
            Text("Manual recovery required")
                .font(AppFont.ui(17, weight: .semibold))
                .foregroundStyle(theme.inkStrong)
            Text(Self.explanation)
                .font(AppFont.ui(13))
                .foregroundStyle(theme.secondaryInk)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if failedSteps.contains("deviceContactCards") {
                // The one step the user can fix: the cards are in their own
                // Contacts, outside this app.
                Text(Self.contactsAdvice)
                    .font(AppFont.ui(13))
                    .foregroundStyle(theme.inkStrong)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            if !failedSteps.isEmpty {
                // Named, not summarised. The user cannot act on "some steps",
                // and support cannot either.
                Text("Could not remove: \(failedSteps.joined(separator: ", "))")
                    .font(AppFont.ui(12))
                    .foregroundStyle(theme.secondaryInk)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            Button(isRetrying ? "Erasing…" : "Try Again") {
                isRetrying = true
                Task {
                    await tryAgain()
                    isRetrying = false
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isRetrying)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bg)
    }

    private static var contactsAdvice: String {
#if os(macOS)
        String(localized: "To remove the cards \(Brand.name) added to Contacts, allow \(Brand.name) to access Contacts in System Settings → Privacy & Security → Contacts, then Try Again. \(Brand.name) needs that access to remove them, or to confirm they are gone.")
#else
        String(localized: "To remove the cards \(Brand.name) added to Contacts, allow \(Brand.name) to access Contacts in Settings → Privacy & Security → Contacts, then Try Again. \(Brand.name) needs that access to remove them, or to confirm they are gone.")
#endif
    }

    private static var explanation: String {
#if os(macOS)
        // Deleting the app from Applications leaves its container, and the
        // wipe's markers in it, so reinstalling alone changes nothing here.
        String(localized: "\(Brand.name) erased what it could from this Mac and could not finish. Some data may still be here, so the app will not open. Fix what is listed below, then Try Again. If it still cannot finish, quit \(Brand.name), delete it and the folder ~/Library/Containers/org.kysecurity.mail, then install it again.")
#else
        String(localized: "\(Brand.name) erased what it could from this device and could not finish. Some data may still be here, so the app will not open. Try Again, or delete \(Brand.name) and install it again to clear it.")
#endif
    }
}

/// The banner shown once after a wipe, above whatever the app came back as.
struct SecurityWipeNoticeBanner: View {
    @Environment(\.theme) private var theme

    let result: WipeResult
    let removal: PhoneRemoval
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(AppFont.ui(13, weight: .semibold))
                Text(message).font(AppFont.ui(12))
                if !removal.leftToThePerson.isEmpty {
                    Text("The server could not be told. Remove this phone in \(Brand.name) on the web.").font(AppFont.ui(12))
                } else if !removal.pending.isEmpty {
                    Text("Still telling the server to remove this phone.").font(AppFont.ui(12))
                }
            }
            .foregroundStyle(theme.inkStrong)
            Spacer(minLength: 8)
            Button("Dismiss", action: onDismiss)
                .buttonStyle(.plain)
                .font(AppFont.ui(12, weight: .semibold))
                .foregroundStyle(theme.accent)
        }
        .padding(12)
        .background(theme.panel)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.line).frame(height: 1)
        }
    }

    private var icon: String {
        if case .complete = result { "checkmark.shield.fill" } else { "exclamationmark.triangle.fill" }
    }

    private var tint: Color {
        if case .complete = result { theme.success } else { theme.danger }
    }

    private var title: String {
        switch result {
        case .complete: "This device was erased"
        case .incomplete: "This device was only partly erased"
        }
    }

    private var message: String {
        switch result {
        case .complete:
            return """
                Too many incorrect attempts, so \(Brand.name) removed the pairing and \
                everything it had stored here. Your mail is still on your server.
                """
        case .incomplete(let steps, let willRetry):
            let named = steps.isEmpty ? "" : " Could not remove: \(steps.joined(separator: ", "))."
            // Two messages, because promising a retry that will never happen
            // tells the user their data will be erased when it will not be.
            return willRetry
                ? "\(Brand.name) could not remove everything and will try again the next time it starts.\(named)"
                : "\(Brand.name) could not remove everything and has stopped trying. Delete and reinstall the app to clear it.\(named)"
        }
    }
}

/// Shown when an erased phone's secret is behind "Require unlock for notifications": only the person can give it
/// up, and until then the server keeps the phone.
struct FinishRemovingPhoneBanner: View {
    @Environment(\.theme) private var theme

    let removal: PhoneRemoval
    @State private var isWorking = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "iphone.slash").foregroundStyle(theme.danger).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Finish removing this phone").font(AppFont.ui(13, weight: .semibold))
                Text("\(Brand.name) is erased here, but the server still trusts this phone. Unlock to remove it.")
                    .font(AppFont.ui(12))
            }
            .foregroundStyle(theme.inkStrong)
            Spacer(minLength: 8)
            Button("Finish") {
                isWorking = true
                Task {
                    await removal.finishBehindUnlock()
                    isWorking = false
                }
            }
            .buttonStyle(.plain)
            .font(AppFont.ui(12, weight: .semibold))
            .foregroundStyle(theme.accent)
            .disabled(isWorking)
        }
        .padding(12)
        .background(theme.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(theme.line).frame(height: 1) }
    }
}
