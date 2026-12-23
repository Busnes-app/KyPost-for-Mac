//
//  KeyringSignInSheet.swift
//  KyPost
//
//  The system's sign-in sheet for "Sign in with Krotri" (iOS), and what connects
//  `KeyringSignInCoordinator` to the running app.
//

#if os(iOS)
import AuthenticationServices
import UIKit

/// One sheet at a time, in a window of its own. The app's window has to stay free to show the
/// lock screen: UIKit presents one thing over a screen, and the sheet stays open while the
/// person leaves to approve the sign-in.
@MainActor
final class KeyringSignInSheet: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var window: UIWindow?
    private var waiting: CheckedContinuation<URL?, any Error>?
    /// A closed sheet may still answer. It must not answer for the next one.
    private var current = 0
    /// Seams for tests: iOS opens no sheet while a system question is over the app, and on a fresh simulator the
    /// one about notifications stays there.
    var scene: @MainActor () -> UIWindowScene? = { activeScene }
    var start: @MainActor (ASWebAuthenticationSession) -> Bool = { $0.start() }

    /// The callback's address, or nil when the person closed the sheet.
    func open(_ url: URL, mail: HostedMail) async throws -> URL? {
        close()
        guard let scene = scene() else { throw KeyringSignInError.unfinished }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.backgroundColor = .clear
        window.isHidden = false
        self.window = window

        current += 1
        let mine = current
        return try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            let session = ASWebAuthenticationSession(
                url: url, callback: .https(host: mail.host, path: HostedMail.callbackPath)
            ) { @Sendable [weak self] callback, error in
                Task { @MainActor [weak self] in
                    if let callback {
                        self?.finish(mine, .success(callback))
                    } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                        self?.finish(mine, .success(nil))
                    } else {
                        self?.finish(mine, .failure(KeyringSignInError.unfinished))
                    }
                }
            }
            session.presentationContextProvider = self
            // The sheet keeps its trusted browser, so a later sign-in needs no approval.
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !start(session) { finish(mine, .failure(KeyringSignInError.unfinished)) }
        }
    }

    func close() {
        session?.cancel()
        finish(current, .success(nil))
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // Set before the session exists, and kept until it ends.
        window!
    }

    private func finish(_ which: Int, _ result: Result<URL?, any Error>) {
        guard which == current, let waiting else { return }
        self.waiting = nil
        session = nil
        window?.isHidden = true
        window = nil
        waiting.resume(with: result)
    }

    private static var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
    }
}

extension KeyringSignInCoordinator {
    /// The one the app uses.
    static func live() -> KeyringSignInCoordinator {
        let coordinator = KeyringSignInCoordinator()
        let sheet = KeyringSignInSheet()
        coordinator.openSheet = { try await sheet.open($0, mail: $1) }
        coordinator.closeSheet = { sheet.close() }
        coordinator.deviceName = { UIDevice.current.name }
        coordinator.onSaved = {
            SingletonGraph.shared.accountAccess.signedIn()
            SingletonGraph.shared.deviceRegistrationService.signInSaved()
            // The push token, the key report and the old phone: the same work as opening the app.
            PushLifecycle.onForeground()
        }
        return coordinator
    }
}
#endif
