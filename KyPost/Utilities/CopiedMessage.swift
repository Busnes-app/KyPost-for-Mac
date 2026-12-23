//
//  CopiedMessage.swift
//  KyPost
//
//  Compose's Copy Message, and taking that copy back.
//
//  Turning on Hostile Location Protection promises that nothing of the mail
//  stays, so the copy goes with the compose windows, and with a wipe — but only
//  while it is still ours: the change count moves with every other copy. The app
//  lock leaves it alone. The person copied it to paste it elsewhere, and the app
//  may lock as soon as they switch away.
//

import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
final class CopiedMessage {
    static let shared = CopiedMessage()

#if os(macOS)
    typealias Pasteboard = NSPasteboard
#else
    typealias Pasteboard = UIPasteboard
    /// iOS drops the copy by itself after this. macOS has no such option.
    private static let lifetime: TimeInterval = 10 * 60
#endif

    private let pasteboard: Pasteboard
    /// ponytail: in memory, so a copy made before the app was restarted stays.
    /// Upgrade path: keep the count in UserDefaults with the boot time.
    private var changeCount: Int?
    private var observation: NotificationObservation?

    init(pasteboard: Pasteboard = .general, center: NotificationCenter = .default) {
        self.pasteboard = pasteboard
        observation = NotificationObservation(center: center, name: .kyPostCloseComposeWindows) { [weak self] in
            self?.takeBack()
        }
    }

    func copy(_ text: String) {
#if os(macOS)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
#else
        pasteboard.setItems(
            [[UTType.utf8PlainText.identifier: text]],
            options: [.expirationDate: Date(timeIntervalSinceNow: Self.lifetime)]
        )
#endif
        changeCount = pasteboard.changeCount
    }

    private func takeBack() {
        guard changeCount == pasteboard.changeCount else { return }
        changeCount = nil
#if os(macOS)
        pasteboard.clearContents()
#else
        pasteboard.items = []
#endif
    }
}
