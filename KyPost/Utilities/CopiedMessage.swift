//
//  CopiedMessage.swift
//  KyPost
//
//  Compose's Copy Message, and taking that copy back.
//
//  Turning on Hostile Location Protection promises that nothing of the mail
//  stays, so the copy goes with the compose windows, and with a wipe — but only
//  while it is still ours. A marker on the copy itself tells: every other copy
//  replaces it, and it is there after a restart too. The app lock leaves the
//  copy alone. The person copied it to paste it elsewhere, and the app may lock
//  as soon as they switch away.
//

import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
struct CopiedMessage {
#if os(macOS)
    typealias Pasteboard = NSPasteboard
#else
    typealias Pasteboard = UIPasteboard
    /// iOS drops the copy by itself after this. macOS has no such option.
    private static let lifetime: TimeInterval = 10 * 60
#endif

    /// Every app can read it, so it says nothing but "copied by this app".
    static let marker = (Bundle.main.bundleIdentifier ?? "KyPost") + ".copied-message"
    static let markerData = Data([1])

    var pasteboard: Pasteboard = .general

    func copy(_ text: String) {
#if os(macOS)
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Self.markerData, forType: .init(Self.marker))
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
#else
        pasteboard.setItems(
            [[UTType.utf8PlainText.identifier: text, Self.marker: Self.markerData]],
            options: [.expirationDate: Date(timeIntervalSinceNow: Self.lifetime)]
        )
#endif
    }

    func takeBack() {
#if os(macOS)
        guard pasteboard.availableType(from: [.init(Self.marker)]) != nil else { return }
        pasteboard.clearContents()
#else
        guard pasteboard.contains(pasteboardTypes: [Self.marker]) else { return }
        pasteboard.items = []
#endif
    }
}
