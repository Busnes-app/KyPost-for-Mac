//
//  AccessPausedView.swift
//  KyPost
//
//  Over the shell while `AccountAccess` is paused (iOS). Nothing was deleted, and a
//  message being written stays open above it, with a way to sign in of its own
//  (`AccessPausedRows` in `ComposeView`).
//

#if os(iOS)
import SwiftUI

struct AccessPausedView: View {
    @Environment(\.theme) private var theme

    let access: AccountAccess
    let pause: AccountAccess.Pause

    @State private var isChecking = false
    @State private var showsSettings = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: pause == .signIn ? "person.crop.circle.badge.exclamationmark" : "pause.circle")
                    .font(.system(size: 40))
                    .foregroundStyle(theme.accent)
                    .accessibilityHidden(true)
                Text(pause == .signIn ? "Sign in again" : "Your organization isn’t active")
                    .font(AppFont.ui(20, weight: .semibold))
                    .foregroundStyle(theme.inkStrong)
                Text(pause.message)
                    .font(AppFont.ui(14))
                    .foregroundStyle(theme.ink)
                    .multilineTextAlignment(.center)
                if pause == .signIn { KrotriSignInRows(signedIn: true) }
                Button {
                    Task {
                        isChecking = true
                        await access.check()
                        isChecking = false
                    }
                } label: {
                    if isChecking { ProgressView().controlSize(.small) } else { Text("Check again") }
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(isChecking)
                // Someone else's sign-in needs Remove Pairing first.
                Button("Settings") { showsSettings = true }
                    .buttonStyle(SecondaryButtonStyle())
            }
            .frame(maxWidth: 420)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(theme.bg)
        .sheet(isPresented: $showsSettings) {
            NavigationStack {
                SettingsView().toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showsSettings = false } }
                }
            }
            .environment(\.theme, theme)
        }
    }
}

/// The same inside a message being written.
struct AccessPausedRows: View {
    @Environment(\.theme) private var theme

    var body: some View {
        if let pause = SingletonGraph.shared.accountAccess.pause {
            VStack(alignment: .leading, spacing: 8) {
                Text(pause.message).font(AppFont.ui(12)).foregroundStyle(theme.ink)
                Text("Your message stays open.").font(AppFont.ui(12)).foregroundStyle(theme.ink)
                if pause == .signIn { KrotriSignInRows(signedIn: true) }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }
}

extension AccountAccess.Pause {
    var message: String {
        switch self {
        case .signIn:
            String(localized: "The server no longer accepts this phone’s sign-in, so your mail and contacts are hidden. Nothing was deleted. Sign in again to see them.")
        case .organization:
            String(localized: "Your mail and contacts are hidden until your organization is active again. Nothing was deleted, and you don’t need to sign in again.")
        }
    }
}

/// Shown once after `AppEnvironment.eraseRemovedAccount`.
struct AccountRemovedBanner: View {
    @Environment(\.theme) private var theme

    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "iphone.slash").foregroundStyle(theme.danger).accessibilityHidden(true)
            Text(message).font(AppFont.ui(12)).foregroundStyle(theme.inkStrong)
            Spacer(minLength: 8)
            Button("Dismiss", action: onDismiss)
                .buttonStyle(.plain)
                .font(AppFont.ui(12, weight: .semibold))
                .foregroundStyle(theme.accent)
        }
        .padding(12)
        .background(theme.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(theme.line).frame(height: 1) }
    }
}
#endif
