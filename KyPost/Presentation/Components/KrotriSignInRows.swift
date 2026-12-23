//
//  KrotriSignInRows.swift
//  KyPost
//
//  "Sign in with Krotri" as rows of a form section (iOS). The attempt lives in
//  `KeyringSignInCoordinator`: the app lock can tear this down while it runs.
//

#if os(iOS)
import SwiftUI

struct KrotriSignInRows: View {
    @Environment(\.theme) private var theme
    @Environment(KeyringSignInCoordinator.self) private var signIn

    /// This device is signed in already, so the button says "again".
    let signedIn: Bool

    var body: some View {
        if signIn.isWorking {
            ProgressView(signIn.phase == .finishing ? "Finishing sign-in…" : "Waiting for sign-in…")
            Button("Cancel") { signIn.cancel() }
                .buttonStyle(SecondaryButtonStyle())
        } else if signedIn {
            Button("Sign In Again") { signIn.start() }
                .buttonStyle(SecondaryButtonStyle())
        } else {
            Button("Sign in with Krotri") { signIn.start() }
                .buttonStyle(PrimaryButtonStyle())
        }
        if let status = signIn.status {
            StatusText(status, kind: .warning, size: 13)
        }
    }
}

/// Why encrypted mail is locked on a signed-in device. Nothing when it is not.
struct MissingMailKeyRows: View {
    @Environment(\.deviceIsEnrolled) private var deviceIsEnrolled
    @Environment(KeyringSignInCoordinator.self) private var signIn

    var body: some View {
        if !deviceIsEnrolled {
            let reason = NoMailKey.now(
                after: signIn.outcome, isHostileLocation: signIn.isHostileLocation(), hasPasscode: signIn.hasPasscode()
            )
            StatusText(reason.message, kind: .warning, size: 13)
            if reason == .setupUnfinished, let url = URL(string: signIn.mail.origin) {
                Link("Open \(Brand.name) in Your Browser", destination: url)
            }
        }
    }
}
#endif
