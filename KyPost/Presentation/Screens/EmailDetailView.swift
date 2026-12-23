//
//  EmailDetailView.swift
//  KyPost
//
//  Read view. HTML bodies render in a themed WebView (matching Android
//  EmailDetailActivity's wrapper); plain-text bodies use the mono font per
//  STYLE_GUIDE §2 (web .email-reader-body-block). Reply/Reply All/Forward
//  open a prefilled composition (ComposeDraft).
//

import QuickLook
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import os

struct EmailDetailView: View {
    @Environment(\.theme) private var theme
    @Environment(\.deviceIsEnrolled) private var deviceIsEnrolled
    @Environment(\.deviceIsSignedIn) private var deviceIsSignedIn
    @Environment(\.self) private var environment
    @Environment(\.dismiss) private var dismiss
#if os(macOS)
    @Environment(\.openWindow) private var openWindow
#endif
    @Environment(\.shellLayout) private var shellLayout
    @Environment(\.presentCompose) private var presentCompose

    let email: Email
    let inboxViewModel: InboxViewModel
    /// Closes the reader once an action moved the message. The iOS shell
    /// passes one so the stack pops and the split's detail empties alike;
    /// without it the reader dismisses itself (macOS pop-out windows).
    var onClose: (() -> Void)?
    /// A macOS pop-out window: the reader is the whole window, with no text
    /// field a bare ⌫ could belong to, so ⌫ deletes the message.
    var isPopOut = false

    /// Fetched lazily on open — the inbox listing has no attachment info.
    @State private var attachments: [EmailAttachment] = []
    @State private var downloadingIndex: Int?
    @State private var quickLookURL: URL?
    /// Downloaded attachment staged for Save As…; non-nil shows the exporter.
    @State private var attachmentExport: AttachmentDocument?
    /// Reply/forward prefill; non-nil presents the compose sheet (iOS only —
    /// macOS opens the "compose" window instead).
    @State private var composeDraft: ComposeDraft?
    /// Drives the Decrypt affordance. Built in `.task` because constructing it
    /// reads the pairing out of the Keychain, which `body` must not do.
    @State private var encryptedRead: EncryptedReadViewModel?
    /// Set when Reply/Reply All/Forward is pressed on a message they are not
    /// available for; drives the explanation.
    @State private var showsReplyUnavailable = false
    /// The calendar-invite card's state; empty until an invite parses.
    @State private var inviteCard = InviteCardModel()
    /// True while Forward downloads the attachments it carries.
    @State private var preparingForward = false
    /// The attachment listing in flight, so Forward can wait for it rather
    /// than read the still-empty `attachments`. Nil on failure.
    @State private var attachmentListing: Task<[EmailAttachment]?, Never>?
    /// The Forward in progress; cancelled when the screen goes away.
    @State private var forwardTask: Task<Bool, Never>?
    /// A moving action is in flight; its buttons wait for the answer.
    @State private var isActing = false
    /// The snooze sheet for this message.
    @State private var showsSnoozePicker = false
    /// Why the relay did not move this message; non-nil shows an alert.
    @State private var actionFailure: String?
    /// The body fetched on open for a row that arrived without one (older
    /// mail). Lives with the screen; the repository caches it only on a
    /// window row.
    @State private var fetchedBody: MailMessageBody?
    @State private var isFetchingBody = false
    /// Why the body could not be fetched. Distinct from "the message has no
    /// body": an empty screen must not pass for a short message.
    @State private var bodyFetchFailure: String?
    /// Why Reply/Forward did not open a draft yet; non-nil shows an alert.
    @State private var draftBlocked: String?
    /// The reader's own toast: a failed attachment, mark-read or Save As.
    /// The inbox's `errorMessage` only renders over an empty list, and a
    /// pop-out window has no list at all.
    @State private var readerNotice: String?
    @State private var readerNoticeTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding()
                .background(theme.panel, in: RoundedRectangle(cornerRadius: Shape.panel))
                .padding([.horizontal, .top])

            if isPhishing {
                // Above the PGP bar deliberately: whether the server could
                // decrypt a message matters less than the message pretending
                // to be from us.
                phishingBanner
                    .padding(.horizontal)
                    .padding(.top, 10)
            }

            if showsPgpChrome {
                pgpBadges
                    .padding(.horizontal)
                    .padding(.top, 10)
                if pgpState != .clientProtected || !deviceIsEnrolled {
                    pgpBanner
                        .padding(.horizontal)
                        .padding(.top, 8)
                }
                decryptControls
                    .padding(.horizontal)
                    .padding(.top, 6)
            }

            // A client-protected message's outer attachments are its PGP/MIME
            // transport parts, not files the sender attached for the reader.
            if pgpState != .clientProtected, !attachments.isEmpty {
                attachmentBar
            }

            if let invite = inviteCard.invite {
                InviteCardView(
                    model: inviteCard,
                    invite: invite,
                    senderEmail: email.senderEmail,
                    phishing: isPhishing
                )
                .padding(.horizontal)
                .padding(.top, 8)
            }

            // The decrypted message's own files, from memory. Shown with the
            // body they came out of and gone with it.
            if let decrypted = encryptedRead?.body, !decrypted.attachments.isEmpty {
                decryptedAttachmentBar(decrypted.attachments)
            }
            if let model = encryptedRead, model.body != nil,
               model.signatureLine != nil || model.attachmentsOmittedMessage != nil {
                decryptedNotices(model)
                    .padding(.horizontal)
                    .padding(.top, 6)
            }

            if let decrypted = encryptedRead?.body {
                decryptedBodyView(decrypted)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .layoutPriority(1)
            } else if suppressesBody {
                Spacer(minLength: 0)
            } else if isFetchingBody {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                Spacer(minLength: 0)
            } else if let bodyFetchFailure {
                bodyFetchFailureView(bodyFetchFailure)
                Spacer(minLength: 0)
            } else if !rendersAsPlainText {
                EmailBodyWebView(html: themedHTML(emailBodyToHTML(shown.body, mode: shown.bodyMode)))
                    .layoutPriority(1)
            } else {
                ScrollView {
                    Text(shown.body)
                        .font(AppFont.ui(15))
                        .lineSpacing(3)
                        .foregroundStyle(theme.inkStrong)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .layoutPriority(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.bg)
        // The sender already belongs in the message header. Repeating it in
        // the navigation bar wastes the scarce vertical space on iPhone.
        .navigationTitle("")
        .toolbar {
            // Reply/Reply All/Forward + Archive/Move/Junk/Delete, matching
            // Android EmailDetailActivity's action row. On iOS they live in
            // the bottom bar — the navigation bar can't fit seven buttons.
#if os(iOS)
            // In the split the bottom of the window belongs to the floating
            // tab bar on iPhone, so the actions join the reader's top bar.
            ToolbarItemGroup(placement: shellLayout == .split ? .primaryAction : .bottomBar) {
                mailActionButtons.tint(theme.ink)
            }
#else
            ToolbarItemGroup {
                mailActionButtons.tint(theme.ink)
            }
#endif
        }
        .modifier(ReaderCommandHandling(
            commands: messageCommands,
            isPopOut: isPopOut,
            canDelete: !isActing && !isLocked && MailAccessGate.isOpen(),
            // Checked again on the key press: enablement is only as fresh
            // as the last redraw. The pairing is read only here, since it
            // is a Keychain read.
            delete: { if keyboardActionsAllowed { act(.delete) } }
        ))
        .sheet(isPresented: $showsSnoozePicker) {
            SnoozePicker { wakeAt in
                showsSnoozePicker = false
                act(.snooze, wakeAt: wakeAt)
            } onCancel: {
                showsSnoozePicker = false
            }
            .environment(\.theme, theme)
        }
#if os(iOS)
        // The mail actions live in the bottom bar; hide the app tab bar
        // while reading so the two don't stack. Only in the stack: in the
        // split the list beside the reader still needs its tabs.
        .toolbarVisibility(shellLayout == .stack ? .hidden : .automatic, for: .tabBar)
        .sheet(item: $composeDraft) { draft in
            ComposeView(draft: draft).environment(\.theme, theme)
        }
#endif
        .alert(
            "Message not changed",
            isPresented: Binding(
                get: { actionFailure != nil },
                set: { if !$0 { actionFailure = nil } }
            )
        ) {
            Button("OK", role: .cancel) { actionFailure = nil }
        } message: {
            Text(actionFailure ?? "")
        }
        .quickLookPreview($quickLookURL)
        .onChange(of: quickLookURL) { old, new in
            guard let old, old != new else { return }
            // A decrypted attachment's file is plaintext: deleted the moment
            // its preview closes, whatever mode the app is in, and by
            // `forget()` if it never does. A no-op for any other file.
            encryptedRead?.discardPreview(old)
            // Hostile Location Protection: the preview file must not outlive
            // the Quick Look session (the disclosed brief-disk-touch gap).
            guard new == nil, hostileLocationProtectionActive else { return }
            try? FileManager.default.removeItem(at: old.deletingLastPathComponent())
        }
        .fileExporter(
            isPresented: Binding(
                get: { attachmentExport != nil },
                set: { if !$0 { attachmentExport = nil } }
            ),
            document: attachmentExport,
            contentType: .data,
            defaultFilename: attachmentExport?.name
        ) { result in
            if case .failure(let error) = result {
                Log.mail.error("Attachment save failed: \(error.localizedDescription)")
                showReaderNotice(String(localized: "Couldn't save the attachment. \(error.localizedDescription)"))
            }
        }
        .toast(message: readerNotice, kind: .danger)
        .alert(
            "Can't quote this message yet",
            isPresented: Binding(
                get: { draftBlocked != nil },
                set: { if !$0 { draftBlocked = nil } }
            )
        ) {
            Button("OK", role: .cancel) { draftBlocked = nil }
        } message: {
            Text(draftBlocked ?? "")
        }
        .alert("Not available for encrypted mail", isPresented: $showsReplyUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Replying to encrypted mail isn't available in the app yet.")
        }
        .task {
            // Bootstrap names the aliases replies leave out; until it
            // answers, they leave out the pairing's address alone.
            await SingletonGraph.shared.pgpSendService.loadIfNeeded()
        }
        .task {
            let listing = Task { await inboxViewModel.attachmentListing(for: email) }
            attachmentListing = listing
            // First: the PGP state the decrypt path reads is computed from the
            // fetched body when the row arrived without one.
            await loadBodyIfNeeded()
            await prepareEncryptedRead()
            do throws(ReaderFailure) {
                try await inboxViewModel.markRead(email)
            } catch {
                showReaderNotice(error.message)
            }
            attachments = await listing.value ?? []
            // After the chips: a slow or hostile invite must not hold up the
            // attachment list. A client-protected message's listing is its
            // PGP/MIME transport, never an invite.
            if pgpState != .clientProtected {
                await inviteCard.load(
                    listing: attachments,
                    source: InviteSource(messageId: email.serverId, folder: email.folder)
                ) { part in
                    try? await inboxViewModel.attachmentData(part, of: email)
                }
            }
        }
        .onChange(of: isLocked) { _, locked in
            guard locked else { return }
            // Nothing decrypted stays on screen, or on disk, behind the lock:
            // the preview and the save panel can sit above the lock cover,
            // and the held key is gone anyway. Decrypt is offered again.
            quickLookURL = nil
            attachmentExport = nil
            encryptedRead?.forget()
        }
        .onDisappear {
            // The plaintext does not outlive the screen showing it.
            encryptedRead?.forget()
            attachmentListing?.cancel()
            forwardTask?.cancel()
        }
    }

    /// Whether this message sits in the server's Snoozed folder, where
    /// Unsnooze replaces Snooze.
    private var isInSnoozed: Bool { Snooze.isSnoozedFolder(email.folder) }

    /// The eight mail actions, in Android's order: reply, reply all, forward,
    /// archive, move, snooze (unsnooze in Snoozed), junk, delete.
    @ViewBuilder
    private var mailActionButtons: some View {
        // Not `.disabled`: a disabled button cannot say why it is disabled.
        // Dimmed instead, and pressing it explains.
        Group {
            Button {
                replyOrExplain { answer(.reply(to: shown, ownAddresses: ownAddresses)) }
            } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
            .help(replyAvailable ? "Reply to the sender" : replyUnavailableHelp)
            Button {
                replyOrExplain { answer(.replyAll(to: shown, ownAddresses: ownAddresses)) }
            } label: {
                Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
            }
            .help(replyAvailable ? "Reply to the sender and all recipients" : replyUnavailableHelp)
            Button {
                replyOrExplain { forward() }
            } label: {
                if preparingForward {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Forward", systemImage: "arrowshape.turn.up.right")
                }
            }
            .disabled(preparingForward)
            .help(replyAvailable ? "Forward this email" : replyUnavailableHelp)
        }
        .opacity(replyAvailable && draftReadiness == .ready ? 1 : 0.4)
        Button {
            act(.archive)
        } label: {
            Label("Archive", systemImage: "archivebox")
        }
        .help("Move to Archive")
        .disabled(isActing)
        Menu {
            ForEach(inboxViewModel.moveTargets(from: email.folder), id: \.self) { target in
                Button(InboxRules.moveTargetLabel(target)) {
                    act(.move, to: target)
                }
            }
        } label: {
            Label("Move to Folder", systemImage: "folder")
        }
        .help("Move to another folder")
        .disabled(isActing)
        if isInSnoozed {
            Button {
                act(.move, to: StandardFolder.inbox)
            } label: {
                Label("Unsnooze", systemImage: "tray.and.arrow.down")
            }
            .help("Return to the Inbox now")
            .disabled(isActing)
        } else {
            Button {
                showsSnoozePicker = true
            } label: {
                Label("Snooze", systemImage: "clock")
            }
            .help("Snooze until later")
            .disabled(isActing)
        }
        Button {
            act(.spam)
        } label: {
            Label("Junk", systemImage: "xmark.bin")
        }
        .help("Move to Junk")
        .disabled(isActing)
        Button(role: .destructive) {
            act(.delete)
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .help("Move to Trash")
        .disabled(isActing)
    }

    /// The Message menu's view of this reader (`MessageCommands.resolve`).
    /// Reply stays enabled where the toolbar's is dimmed, for the same
    /// reason: pressing it explains why it is unavailable.
    private var messageCommands: MessageCommands {
        let movable = !isActing
        return MessageCommands(
            reply: { replyOrExplain { answer(.reply(to: shown, ownAddresses: ownAddresses)) } },
            replyAll: { replyOrExplain { answer(.replyAll(to: shown, ownAddresses: ownAddresses)) } },
            forward: preparingForward ? nil : { replyOrExplain { forward() } },
            archive: movable ? { act(.archive) } : nil,
            junk: movable ? { act(.spam) } : nil,
            delete: movable ? { act(.delete) } : nil,
            snooze: movable && !isInSnoozed ? { showsSnoozePicker = true } : nil,
            unsnooze: movable && isInSnoozed ? { act(.move, to: StandardFolder.inbox) } : nil,
            // Opening the message already marked it read.
            markRead: nil
        )
    }

    /// Runs a moving action now — the reader's actions are not undoable —
    /// and leaves the screen only once the relay confirmed this message. A
    /// rejection keeps the reader open and says why.
    private func act(_ action: MailMoveAction, to target: String? = nil, wakeAt: Date? = nil) {
        guard !isActing else { return }
        isActing = true
        Task {
            let failure = await inboxViewModel.performNow(action, on: email, to: target, wakeAt: wakeAt)
            isActing = false
            if let failure {
                actionFailure = failure
            } else if let onClose {
                onClose()
            } else {
                dismiss()
            }
        }
    }

    /// Attachment chips; tapping downloads to a temp file and Quick Looks it.
    private var attachmentBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    Button {
                        openAttachment(attachment)
                    } label: {
                        HStack(spacing: 6) {
                            if downloadingIndex == attachment.index {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "paperclip")
                                    .font(.system(size: 11))
                            }
                            // Flattened, as the decrypted chips are.
                            Text(displayHeaderText(attachment.name))
                                .font(AppFont.ui(12, weight: .medium))
                                .foregroundStyle(theme.inkStrong)
                                .lineLimit(1)
                            Text(attachment.size.formatted(.byteCount(style: .file)))
                                .font(AppFont.ui(10))
                                .foregroundStyle(theme.secondaryInk)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(theme.panel, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(downloadingIndex != nil)
                    .help("Click to preview; right-click to save")
                    .contextMenu {
                        if hostileLocationProtectionActive {
                            // Visible, not silent: say why saving is gone.
                            Button("Saving is off during Hostile Location Protection") {}
                                .disabled(true)
                        } else {
                            Button {
                                saveAttachment(attachment)
                            } label: {
                                Label("Save As…", systemImage: "square.and.arrow.down")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
        }
    }

    /// Reply and Reply All, as this mail's account.
    private func answer(_ draft: ComposeDraft) {
        guard let draft = inboxViewModel.owned(draft) else { return showReaderNotice(composeWithoutAccountNotice) }
        compose(draft)
    }

    /// Opens a prefilled composition: its own window on macOS (matching
    /// plain compose), a sheet on iOS.
    private func compose(_ draft: ComposeDraft) {
#if os(macOS)
        openWindow(id: "compose", value: draft)
#else
        // The shell's sheet when there is one: it sits above the stack/split
        // switch, so a rotation or a fold cannot take the draft with it.
        if let presentCompose {
            presentCompose(draft)
        } else {
            composeDraft = draft
        }
#endif
    }

    private var replyAvailable: Bool { mayReplyOrForward(pgpState) }

    private var replyUnavailableHelp: String {
        String(localized: "Replying to encrypted mail isn't available in the app yet.")
    }

    private var draftReadiness: DraftBodyReadiness {
        draftBodyReadiness(for: email, fetchedBody: fetchedBody, fetchFailed: bodyFetchFailure != nil)
    }

    private func replyOrExplain(_ action: () -> Void) {
        guard replyAvailable else {
            showsReplyUnavailable = true
            return
        }
        // A draft built before the body arrives quotes nothing, and a draft
        // is not rebuilt when the body lands.
        switch draftReadiness {
        case .ready:
            action()
        case .loading:
            draftBlocked = String(localized: "This message is still loading. Reply and Forward are available once it has.")
        case .failed:
            draftBlocked = String(localized: "This message's text couldn't be loaded, so it can't be quoted. Use Try again, then reply or forward.")
        }
    }

    /// Forward carries the original's attachments. They travel beside the
    /// draft through `ForwardAttachmentHandoff`, never inside it — the draft
    /// is a scene value state restoration writes to disk.
    ///
    /// Waits for the attachment listing when it has not landed yet, and opens
    /// nothing if a session boundary passes or the account changes meanwhile (`runForward`).
    private func forward() {
        guard forwardTask == nil else { return }
        let started = inboxViewModel.startForward(
            .forward(shown), of: email, listing: attachmentListing.map { pending in { await pending.value } }, open: compose
        )
        guard let started else { return showReaderNotice(composeWithoutAccountNotice) }
        preparingForward = true
        forwardTask = started
        Task {
            _ = await started.value
            preparingForward = false
            forwardTask = nil
        }
    }

    private var isLocked: Bool { SingletonGraph.shared.appLockManager.isLocked }

    /// ⌫ acts only where the Message menu would (`MessageCommands.resolve`):
    /// a key press reaches a pop-out behind `LockedOverlay`, which covers the
    /// window but takes no keys.
    private var keyboardActionsAllowed: Bool {
        !isLocked && MailAccessGate.isOpen() && SingletonGraph.shared.securePairingStore.isPaired
    }

    /// Our own addresses and aliases, left out of replies.
    private var ownAddresses: [String] {
        SingletonGraph.shared.pgpSendService.ownAddresses
    }

    private var hostileLocationProtectionActive: Bool {
        SingletonGraph.shared.hostileLocationProtectionStore.enabled
    }

    private func openAttachment(_ attachment: EmailAttachment) {
        downloadingIndex = attachment.index
        Task {
            do throws(ReaderFailure) {
                let url = try await inboxViewModel.downloadAttachment(attachment, of: email)
                // A lock that landed during the download wins: the preview
                // can sit above the lock cover (see the lock handler). The
                // file goes too, as it would when a preview closes.
                if isLocked {
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                } else {
                    quickLookURL = url
                }
            } catch {
                showReaderNotice(error.message)
            }
            downloadingIndex = nil
        }
    }

    /// Downloads an attachment's bytes and stages them for the save panel.
    private func saveAttachment(_ attachment: EmailAttachment) {
        downloadingIndex = attachment.index
        Task {
            do throws(ReaderFailure) {
                let data = try await inboxViewModel.attachmentData(attachment, of: email)
                // As above: the save panel can sit above the lock cover too.
                if !isLocked {
                    attachmentExport = AttachmentDocument(name: safeAttachmentFileName(attachment.name), data: data)
                }
            } catch {
                showReaderNotice(error.message)
            }
            downloadingIndex = nil
        }
    }

    /// Shows `message` on the reader's toast for a few seconds.
    private func showReaderNotice(_ message: String) {
        readerNotice = message
        readerNoticeTask?.cancel()
        readerNoticeTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            readerNotice = nil
        }
    }

    /// The row with the fetched body in place of a missing one: what the
    /// screen renders and what Reply/Forward quote.
    /// A body that came from the cache also carries that row's OpenPGP state.
    private var shown: Email { emailWithFetchedBody(email, fetchedBody) }

    /// Fetches the body of a row that arrived without one (older mail). A
    /// failure says so instead of rendering an empty message.
    private func loadBodyIfNeeded() async {
        guard fetchedBody == nil, MailRepository.needsBodyFetch(email) else { return }
        isFetchingBody = true
        bodyFetchFailure = nil
        do {
            fetchedBody = try await inboxViewModel.loadBody(for: email)
        } catch {
            bodyFetchFailure = MailOutcome.from(error).userMessage
                ?? String(localized: "Unable to connect to the mail server.")
        }
        isFetchingBody = false
    }

    private func bodyFetchFailureView(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(AppFont.ui(13))
                .foregroundStyle(theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Button("Try again") {
                Task { await loadBodyIfNeeded() }
            }
            .font(AppFont.ui(12, weight: .medium))
            .buttonStyle(.borderless)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }

    /// Builds the reader and decrypts immediately when the key is already
    /// held. A sealed key leaves the explicit Decrypt action to raise the
    /// unlock prompt.
    @MainActor
    private func prepareEncryptedRead() async {
        guard pgpState == .clientProtected else {
            encryptedRead = nil
            return
        }
        let model = EncryptedReadViewModel(
            reader: SingletonGraph.shared.makeEncryptedMessageReader(),
            mailbox: email.folder,
            messageId: email.serverId,
            sender: email.senderEmail
        )
        encryptedRead = model
        await model.attemptWithoutPrompting()
    }

    /// The decrypted message. Rendered from the view model's in-memory copy;
    /// nothing here writes it back to the store.
    @ViewBuilder
    private func decryptedBodyView(_ decrypted: DecryptedBody) -> some View {
        if let html = encryptedRead?.renderedHTML ?? decrypted.html, !html.isEmpty {
            EmailBodyWebView(html: themedHTML(html))
        } else {
            ScrollView {
                Text(decrypted.plain ?? "")
                    .font(AppFont.ui(15))
                    .lineSpacing(3)
                    .foregroundStyle(theme.inkStrong)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding()
            }
        }
    }

    /// The Decrypt row: button, progress, and the outcome's own sentence.
    @ViewBuilder
    private var decryptControls: some View {
        if let model = encryptedRead, model.isAvailable {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if model.isWorking {
                        ProgressView().controlSize(.small)
                        Text("Decrypting…")
                            .font(AppFont.ui(12))
                            .foregroundStyle(theme.ink)
                    }
                    if model.showsDecryptButton {
                        Button("Decrypt this email") {
                            Task { await model.decrypt() }
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .frame(width: 180)
                    }
                    // Only where retrying could actually change the answer.
                    // `noEncryptedContent` is terminal, and a Retry that
                    // cannot succeed teaches the user their mail is broken.
                    if model.showsRetryButton {
                        Button("Try again") {
                            Task { await model.decrypt() }
                        }
                        .font(AppFont.ui(12, weight: .medium))
                        .buttonStyle(.borderless)
                    }
                    Spacer(minLength: 0)
                }
                if let message = model.statusMessage {
                    Text(message)
                        .font(AppFont.ui(12))
                        .foregroundStyle(theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// What stays visible once plaintext is on screen: the signature line and
    /// a dropped-attachment notice.
    private func decryptedNotices(_ model: EncryptedReadViewModel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let line = model.signatureLine {
                // A sender verdict is shown with the pinned address or what
                // the signing key names — never the server's resolved sender
                // as an identity it did not earn on this device.
                Group {
                    if signatureIsAlarming(model.signature) {
                        StatusText(line, kind: .danger, size: 12)
                    } else {
                        Text(line)
                            .font(AppFont.ui(12))
                            .foregroundStyle(theme.ink)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if let warning = model.signatureIdentityWarning {
                StatusText(warning, kind: .danger, size: 12)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let omitted = model.attachmentsOmittedMessage {
                Text(omitted)
                    .font(AppFont.ui(12))
                    .foregroundStyle(theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Chips for the decrypted message's own files. Tap previews through a
    /// staged temp file; Save As writes only where the user chooses, and is
    /// refused under Hostile Location Protection like any other attachment.
    private func decryptedAttachmentBar(_ parts: [DecryptedAttachment]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(parts) { part in
                    Button {
                        if let model = encryptedRead, let url = model.stageForPreview(part) {
                            quickLookURL = url
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "paperclip")
                                .font(.system(size: 11))
                            // Flattened: a sender-chosen name must not reverse
                            // itself with a bidi override.
                            Text(displayHeaderText(part.name))
                                .font(AppFont.ui(12, weight: .medium))
                                .foregroundStyle(theme.inkStrong)
                                .lineLimit(1)
                            Text(part.data.count.formatted(.byteCount(style: .file)))
                                .font(AppFont.ui(10))
                                .foregroundStyle(theme.secondaryInk)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(theme.panel, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Click to preview; right-click to save")
                    .contextMenu {
                        if hostileLocationProtectionActive {
                            Button("Saving is off during Hostile Location Protection") {}
                                .disabled(true)
                        } else {
                            Button {
                                attachmentExport = AttachmentDocument(
                                    name: safeAttachmentFileName(part.name),
                                    data: part.data
                                )
                            } label: {
                                Label("Save As…", systemImage: "square.and.arrow.down")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Flattened like the To/Cc lines: a sender-chosen line break or
            // bidi override must not forge a header line or reverse text.
            // A decrypted message's real subject rides inside the ciphertext;
            // the outer one is a placeholder (`outerPlaceholderSubject`).
            let subject = displayHeaderText(shownSubject(outer: email.subject, decrypted: encryptedRead?.body))
            Text(subject.isEmpty ? "(No subject)" : subject)
                .font(AppFont.ui(20, weight: .semibold))
                .foregroundStyle(theme.inkStrong)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                AvatarView(name: email.senderName.isEmpty ? email.senderEmail : email.senderName)
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayHeaderText(email.senderName.isEmpty ? email.senderEmail : email.senderName))
                        .font(AppFont.ui(15, weight: .medium))
                        .foregroundStyle(theme.inkStrong)
                    Text(displayHeaderText(email.senderEmail))
                        .font(AppFont.ui(12))
                        .foregroundStyle(theme.secondaryInk)
                    recipientLines
                }
                Spacer()
                if Email.isKnownDate(email.receivedAt) {
                    Text(email.receivedAt, format: .dateTime.day().month().hour().minute())
                        .font(AppFont.ui(12))
                        .foregroundStyle(theme.secondaryInk)
                }
            }

            if !email.keywords.allSatisfy(isSystemKeyword) {
                HStack(spacing: 6) {
                    ForEach(email.keywords.filter { !isSystemKeyword($0) }.sorted(), id: \.self) { keyword in
                        // The list row's chip: outlined, in ink.
                        Text(keyword)
                            .font(AppFont.ui(11, weight: .medium))
                            .foregroundStyle(theme.ink)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().strokeBorder(theme.line, lineWidth: 1))
                    }
                }
            }
        }
    }

    /// To and Cc under the sender, flattened to one line each so a display
    /// name cannot forge a labelled line or reverse an address. Hidden when
    /// the row carries no recipients.
    @ViewBuilder
    private var recipientLines: some View {
        let lines = detailRecipientLines(to: email.sentTo, cc: email.cc)
        if let to = lines.to {
            Text("To: \(to)")
                .font(AppFont.ui(12))
                .foregroundStyle(theme.secondaryInk)
                .lineLimit(3)
                .textSelection(.enabled)
        }
        if let cc = lines.cc {
            Text("Cc: \(cc)")
                .font(AppFont.ui(12))
                .foregroundStyle(theme.secondaryInk)
                .lineLimit(3)
                .textSelection(.enabled)
        }
    }

    /// Native wrapping `Text` rather than WebKit. Driven by the relay's
    /// `bodyMode` when it sent one — sniffing a body the server has already
    /// described is what this replaced. See EmailBodyRendering.swift.
    private var rendersAsPlainText: Bool {
        isPlainTextBody(shown.body, mode: shown.bodyMode)
    }

    private var isPhishing: Bool { isFlaggedPhishing(email.keywords) }

    /// Wording is deliberate and matches Android's `email_phishing_warning`:
    /// it names the concrete protection applied, and it tells the user the one
    /// thing that actually stops the attack — that a pairing request they did
    /// not start is never legitimate.
    private var phishingBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(theme.danger)
            Text(phishingWarningText)
                .font(AppFont.ui(12))
                .foregroundStyle(theme.inkStrong)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.dangerSoft, in: RoundedRectangle(cornerRadius: Shape.field))
        .overlay(
            RoundedRectangle(cornerRadius: Shape.field)
                .strokeBorder(theme.danger.opacity(0.4), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private var phishingWarningText: String {
        "This message impersonates \(Brand.name). Links to \(Brand.name) app addresses have been blocked. "
            + "\(Brand.name) will never ask you to confirm a pairing request by email — never approve "
            + "one you did not start yourself, on this device."
    }

    private var pgpState: PgpMessageState {
        pgpMessageState(
            pgpEncrypted: shown.pgpEncrypted,
            pgpDecryptError: shown.pgpDecryptError,
            body: shown.body
        )
    }

    /// PGP controls explain or unlock an unreadable message. Once plaintext is
    /// visible they are redundant and the message gets the space back.
    private var showsPgpChrome: Bool {
        pgpState != .none && encryptedRead?.body == nil
    }

    /// Neither unreadable state has content to render; showing an empty
    /// WebView for them is the defect this change fixes.
    private var suppressesBody: Bool {
        pgpState == .clientProtected || pgpState == .decryptFailed
    }

    /// Wraps the message HTML in the same themed scaffold Android uses
    /// (EmailDetailActivity), so colors track the active palette.
    private func themedHTML(_ body: String) -> String {
        """
        <html>
        <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1" />
            <style>
                body {
                    font-family: "Space Grotesk", system-ui, -apple-system, sans-serif;
                    font-size: 15px;
                    line-height: 1.5;
                    color: \(cssHex(theme.inkStrong));
                    background-color: \(cssHex(theme.bg));
                    margin: 0;
                    padding: 12px;
                    word-break: break-word;
                    overflow-wrap: anywhere;
                }
                *, *::before, *::after {
                    box-sizing: border-box;
                    max-width: 100%;
                    overflow-wrap: anywhere !important;
                    word-break: break-word !important;
                    white-space: normal !important;
                }
                a { color: \(cssHex(theme.link)); text-decoration: underline; }
                img { max-width: 100%; height: auto; }
                table { width: 100% !important; table-layout: fixed; }
                td, th { overflow-wrap: anywhere; word-break: break-word; }
                body pre { white-space: pre-wrap !important; overflow-wrap: anywhere; }
            </style>
        </head>
        <body>\(body)</body>
        </html>
        """
    }

    private func cssHex(_ color: Color) -> String {
        let resolved = color.resolve(in: environment)
        func channel(_ value: Float) -> Int {
            Int((max(0, min(1, value)) * 255).rounded())
        }
        return String(
            format: "#%02X%02X%02X",
            channel(resolved.red), channel(resolved.green), channel(resolved.blue)
        )
    }

    /// Mirrors the web reader's two security badges (frontend ReadPage.tsx).
    @ViewBuilder
    private var pgpBadges: some View {
        HStack(spacing: 6) {
            StatusBadgeView(
                label: pgpState == .decryptFailed ? "PGP: could not decrypt" : "PGP: encrypted",
                isActive: pgpState != .decryptFailed
            )
            if showsSignaturePill(state: pgpState, signed: shown.pgpSigned) {
                StatusBadgeView(
                    label: shown.pgpVerified ? "signature verified" : "signature not verified",
                    isActive: shown.pgpVerified
                )
            }
            Spacer(minLength: 0)
        }
    }

    /// Same shape as remoteContentBanner below. Copy is ported verbatim from
    /// kypost-android's strings.xml — do not reword.
    @ViewBuilder
    private var pgpBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: pgpState == .decryptFailed ? "exclamationmark.triangle.fill" : "lock.fill")
                .foregroundStyle(theme.secondaryInk)
            Text(pgpBannerText)
                .font(AppFont.ui(12))
                .foregroundStyle(theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(theme.panel, in: RoundedRectangle(cornerRadius: Shape.field))
    }

    private var pgpBannerText: String {
        switch pgpState {
        case .clientProtected:
            // The unenrolled copy is Android's, verbatim, and stays that way.
            // The enrolled copy is new because the old sentence became false
            // the moment this device could hold a key: telling someone their
            // mail "can't be read here" while a Decrypt button sits beneath it
            // is worse than saying nothing.
            if deviceIsEnrolled {
                "This message is end-to-end encrypted. This device holds your key, so it can be decrypted here."
            } else if deviceIsSignedIn {
                "This message is end-to-end encrypted, and this device does not have your key. Settings says how to get it."
            } else {
                "This message is end-to-end encrypted. Enroll this device in Settings to decrypt it here."
            }
        case .decryptFailed:
            "This message is encrypted and couldn't be decrypted: \(shown.pgpDecryptError)"
        case .decryptedByServer:
            "This message was encrypted. The server decrypted it to show it here."
        case .none:
            ""
        }
    }
}

/// Publishes the reader to the Message menu, and takes ⌫.
private struct ReaderCommandHandling: ViewModifier {
    let commands: MessageCommands
    let isPopOut: Bool
    let canDelete: Bool
    let delete: () -> Void

    func body(content: Content) -> some View {
        content
#if os(macOS)
            // macOS only, like the menu reading it. `MessageCommands` holds
            // closures, so every body pass publishes a new value; on iOS
            // (26.5, iPhone stack) that republish re-ran layout forever and
            // hung the app the moment a message was pushed.
            .focusedSceneValue(\.readerMessageCommands, commands)
            // ⌫ in a pop-out. Never in the main window, where a bare ⌫
            // shortcut would fire while typing in the search field; there the
            // list's `onDeleteCommand` (undoable) takes it, or this one when
            // the reader holds focus.
            .onDeleteCommand { if canDelete { delete() } }
            .background {
                if isPopOut {
                    Button("Delete") { delete() }
                        .keyboardShortcut(.delete, modifiers: [])
                        .disabled(!canDelete)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
            }
#endif
    }
}

/// Wraps downloaded attachment bytes for `fileExporter`. The generic `.data`
/// content type keeps the attachment's own filename extension authoritative.
private struct AttachmentDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }

    var name: String
    var data: Data

    init(name: String, data: Data) {
        self.name = name
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        name = configuration.file.filename ?? "attachment"
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Renders one email's HTML; link taps open in the default browser instead
/// of navigating the message view.
///
/// Sender-controlled HTML is untrusted input, the same way it is in any mail
/// client: JavaScript execution is disabled unconditionally (mainstream mail
/// clients — Apple Mail, Thunderbird, Outlook — do the same in their message
/// view), remote resources are blocked by default, matching those clients'
/// "load remote content" opt-in, and navigation out of the message is
/// default-deny (see `navigationPolicy`) so the block can't be walked around
/// with a redirect. Together: a message can't silently beacon home or probe
/// the local network the moment it's opened.
///
/// The block is two layers, and the rule list is the one that counts:
/// `loadsSubresources = false` covers what WebKit calls a subresource, and
/// `RemoteContentBlocker` refuses every other load a document can make on its
/// own — preconnect, prefetch, `<a ping>`, CSS fonts and imports, posters.
/// The list is installed before the first load and removed only for the
/// message whose banner was pressed (`remoteContentAllowedFor`).
struct EmailBodyWebView: View {
    let html: String

    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL
    @State private var page: WebPage?
    /// The document the user allowed remote content for. Keyed by the HTML
    /// itself, so a different message (or a re-render) starts blocked again
    /// rather than inheriting one message's opt-in.
    @State private var remoteContentAllowedFor: String?
    /// The rule list could not be compiled; the message is not rendered.
    @State private var blockerUnavailable = false

    private var allowsRemoteContent: Bool { remoteContentAllowedFor == html }

    private struct LoadKey: Equatable {
        let html: String
        let allowsRemoteContent: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !allowsRemoteContent {
                remoteContentBanner
                    .padding(.horizontal)
                    .padding(.vertical, 10)
            }
            Group {
                if blockerUnavailable {
                    Text("This message can't be shown safely: remote content couldn't be blocked.")
                        .font(AppFont.ui(13))
                        .foregroundStyle(theme.ink)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if let page {
                    WebView(page)
                        .webViewBackForwardNavigationGestures(.disabled)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: LoadKey(html: html, allowsRemoteContent: allowsRemoteContent)) {
            // Rebuilt (not reused) whenever `allowsRemoteContent` changes —
            // `loadsSubresources` and the rule list are fixed at configuration
            // time, so opting in to remote content requires a fresh WebPage.
            page = nil
            do {
                let page = try await Self.makePage(
                    allowsRemoteContent: allowsRemoteContent,
                    openURL: openURL
                )
                guard !Task.isCancelled else { return }
                blockerUnavailable = false
                self.page = page
                _ = page.load(html: html)
            } catch {
                // Fail closed: without the list a message could beacon past
                // `loadsSubresources`, so it is not rendered at all.
                Log.mail.error("Remote content blocker unavailable: \(error.localizedDescription)")
                blockerUnavailable = true
            }
        }
    }

    /// The reader's page: hardened configuration, and the default-deny
    /// navigation decider. Async because the rule list compiles once per
    /// process before the first message renders. Shared by the view and its
    /// tests, so the tests exercise exactly what the reader runs; `testing`
    /// only lets a test add a URL scheme handler to count what is fetched.
    static func makePage(
        allowsRemoteContent: Bool,
        openURL: OpenURLAction,
        testing: (inout WebPage.Configuration) -> Void = { _ in }
    ) async throws -> WebPage {
        let blocker = allowsRemoteContent ? nil : try await RemoteContentBlocker.ruleList()
        var configuration = makeConfiguration(allowsRemoteContent: allowsRemoteContent, blocker: blocker)
        testing(&configuration)
        return WebPage(
            configuration: configuration,
            navigationDecider: LinksOpenExternally(openURL: openURL)
        )
    }

    private var remoteContentBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "shield.lefthalf.filled")
                .foregroundStyle(theme.secondaryInk)
            Text("Remote images and content are blocked.")
                .font(AppFont.ui(12))
                .foregroundStyle(theme.ink)
            Spacer(minLength: 8)
            Button("Load Remote Content") { remoteContentAllowedFor = html }
                .font(AppFont.ui(12, weight: .medium))
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(theme.panel, in: RoundedRectangle(cornerRadius: Shape.field))
    }

    /// Pure so the hardening it applies (JS off unconditionally, remote
    /// content gated) is directly testable. `blocker` is
    /// `RemoteContentBlocker`'s list; it is installed whenever remote content
    /// is not allowed, and a caller that blocks without one is refused.
    static func makeConfiguration(
        allowsRemoteContent: Bool,
        blocker: WKContentRuleList?
    ) -> WebPage.Configuration {
        precondition(allowsRemoteContent || blocker != nil, "Blocking remote content needs the rule list")
        var configuration = WebPage.Configuration()
        configuration.defaultNavigationPreferences.allowsContentJavaScript = false
        configuration.loadsSubresources = allowsRemoteContent
        if !allowsRemoteContent, let blocker {
            configuration.userContentController.add(blocker)
        }
        // A mail reader has no reason to keep website state. The default store
        // is the persistent one, so once the user loaded remote content for a
        // single message, WebKit's on-disk cache retained a record of which
        // messages were opened — and Hostile Location Protection never cleared
        // it, because nothing outside AppDatabase knew that mode existed.
        configuration.websiteDataStore = .nonPersistent()
        return configuration
    }

    /// What a navigation out of the message body is allowed to do.
    enum BodyNavigation: Equatable {
        /// The message document itself loading from memory.
        case allow
        case openInBrowser(URL)
        case block
    }

    /// Default-deny, and pure so the rule is testable without WebKit.
    ///
    /// Disabling JavaScript does not make this view's navigation safe on its
    /// own, and neither does `loadsSubresources`: a `<meta http-equiv=
    /// "refresh">` is plain HTML and a main-frame navigation, so it is neither
    /// script nor subresource. Allowing everything that isn't a link tap would
    /// let a message redirect the reader to a page of the sender's choosing
    /// the instant it opens — a read receipt that walks straight past the
    /// blocked-remote-content banner, rendering the sender's page inside the
    /// reader's own chrome. So: link taps go to the browser, the in-memory
    /// document loads, everything else is dropped.
    nonisolated static func navigationPolicy(
        url: URL?,
        isLinkActivation: Bool
    ) -> BodyNavigation {
        // `page.load(html:)` serves the message against an `about:` base URL;
        // that navigation is the message itself and has to go through.
        let scheme = url?.scheme?.lowercased()
        if scheme == "about" { return .allow }
        guard let url else { return .block }
        // Handing a link tap to `openURL` hands it to the system, and the
        // system routes this app's own scheme straight back into this app. A
        // `kypost://native-pair` link in a message would therefore raise the
        // pairing confirmation on top of the sender's pretext — the attacker
        // supplies the story, and we supply the dialog. The message body is
        // never allowed to reach the app's own URL handlers.
        //
        // Restricted to http/https rather than blocking a list of schemes:
        // a mail body has no business opening `file:`, `tel:` or any other
        // scheme some installed app claims either, and a denylist would need
        // updating every time one appears.
        guard scheme == "http" || scheme == "https" else { return .block }
        return isLinkActivation ? .openInBrowser(url) : .block
    }

    private struct LinksOpenExternally: WebPage.NavigationDeciding {
        let openURL: OpenURLAction

        func decidePolicy(
            for action: WebPage.NavigationAction,
            preferences: inout WebPage.NavigationPreferences
        ) async -> WKNavigationActionPolicy {
            switch EmailBodyWebView.navigationPolicy(
                url: action.request.url,
                isLinkActivation: action.navigationType == .linkActivated
            ) {
            case .allow:
                return .allow
            case .openInBrowser(let url):
                openURL(url)
                return .cancel
            case .block:
                return .cancel
            }
        }
    }
}

/// `email` as the reader shows it and Reply/Forward quote it: with the body
/// fetched on open in place of the missing one, and a cached body's OpenPGP
/// state (`MailMessageBody.applied(to:)`).
nonisolated func emailWithFetchedBody(_ email: Email, _ fetched: MailMessageBody?) -> Email {
    fetched?.applied(to: email) ?? email
}

/// Whether Reply, Reply All and Forward may build a draft from `email` yet.
enum DraftBodyReadiness: Equatable {
    case ready
    /// The body the draft must quote is still being fetched.
    case loading
    /// The fetch failed; the draft would quote nothing.
    case failed
}

/// A row that needs its body fetched (`MailRepository.needsBodyFetch`) is
/// ready only once the fetch answered; any other row is ready at once.
nonisolated func draftBodyReadiness(
    for email: Email,
    fetchedBody: MailMessageBody?,
    fetchFailed: Bool
) -> DraftBodyReadiness {
    guard MailRepository.needsBodyFetch(email), fetchedBody == nil else { return .ready }
    return fetchFailed ? .failed : .loading
}
