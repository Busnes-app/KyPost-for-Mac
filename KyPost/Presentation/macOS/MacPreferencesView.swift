//
//  MacPreferencesView.swift
//  KyPost
//
//  Native macOS Settings window (Cmd+,): toolbar-style tabs with grouped
//  forms, standard controls, and the theme accent as tint — per the style
//  guide's "stay native wins" rule.
//

#if os(macOS)
import SwiftUI

struct MacPreferencesView: View {
    @Environment(ThemeManager.self) private var themeManager

    @State private var viewModel = SettingsViewModel(
        securePairingStore: SingletonGraph.shared.securePairingStore,
        pushSettingsStore: SingletonGraph.shared.pushSettingsStore,
        desktopSessionStore: SingletonGraph.shared.desktopSessionStore,
        mailRepository: SingletonGraph.shared.mailRepository,
        keywordRepository: SingletonGraph.shared.keywordRepository,
        contactsSettingsStore: SingletonGraph.shared.contactsSettingsStore,
        systemContactsExporter: SingletonGraph.shared.systemContactsExporter,
        deviceRegistrationService: SingletonGraph.shared.deviceRegistrationService,
        deregisterDeviceUseCase: SingletonGraph.shared.deregisterDeviceUseCase,
        pushNotificationDispatcher: SingletonGraph.shared.pushNotificationDispatcher,
        erasePreservedStore: SingletonGraph.shared.erasePreservedStoreStep,
        securityWipe: SingletonGraph.shared.securityWipe,
        phoneRemoval: SingletonGraph.shared.phoneRemoval,
        enrollmentVault: SingletonGraph.shared.enrollmentVault,
        appLockManager: SingletonGraph.shared.appLockManager,
        pushRepository: SingletonGraph.shared.pushRepository,
        recipientPinStore: SingletonGraph.shared.recipientPinStore,
        mailSignatureStore: SingletonGraph.shared.mailSignatureStore,
        pgpSendService: SingletonGraph.shared.pgpSendService,
        onUnpaired: { SingletonGraph.shared.inboxViewModel.forgetAccount() },
        pairingDisplayOverride: SingletonGraph.shared.pairingDisplayOverride,
        contactSyncRepository: SingletonGraph.shared.contactSyncRepository
    )

    var body: some View {
        TabView {
            ConnectionPane(viewModel: viewModel)
                .tabItem { Label("Connection", systemImage: "link") }

            AppearancePane()
                .tabItem { Label("Appearance", systemImage: "paintpalette") }

            KeywordsPane(viewModel: viewModel)
                .tabItem { Label("Keywords", systemImage: "tag") }

            SignatureSettingsView()
                .tabItem { Label("Signature", systemImage: "signature") }

            ContactsPane(viewModel: viewModel)
                .tabItem { Label("Contacts", systemImage: "person.crop.circle") }

            NotificationsPane(viewModel: viewModel)
                .tabItem { Label("Notifications", systemImage: "bell") }

            EncryptionPane()
                .tabItem { Label("Encryption", systemImage: "lock.shield") }

            SecurityPane()
                .tabItem { Label("Security", systemImage: "lock") }

        }
        .frame(width: 700, height: 460)
        .tint(themeManager.palette.accent)
        .themed(themeManager)
    }
}

// MARK: - Connection

private struct ConnectionPane: View {
    @Environment(ThemeManager.self) private var themeManager
    @Bindable var viewModel: SettingsViewModel
    @State private var showPairingSheet = false
    @State private var showUnpairConfirmation = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    StatusBadgeView(
                        label: viewModel.pairingDisplay != nil ? "Paired" : "Not paired",
                        isActive: viewModel.pairingDisplay != nil
                    )
                }
                if let pairing = viewModel.pairingDisplay {
                    LabeledContent("Server", value: pairing.serverHost)
                    if let account = pairing.account {
                        LabeledContent("Account") {
                            Text(account)
                                .font(AppFont.mono(11))
                                .textSelection(.enabled)
                        }
                    }
                    if let deviceId = pairing.deviceId {
                        LabeledContent("Device ID") {
                            Text(deviceId)
                                .font(AppFont.mono(11))
                                .textSelection(.enabled)
                        }
                    }
                } else {
                    Text(PairingInstructions.macConnection)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Relay")
            }

            Section {
                HStack {
                    if viewModel.pairingDisplay != nil {
                        Button("Test Connection") {
                            Task { await viewModel.testConnection() }
                        }
                        Button("Paste Pairing Link…") { showPairingSheet = true }
                        Spacer()
                        Button("Remove Pairing", role: .destructive) {
                            Task {
                                await viewModel.prepareUnpair()
                                showUnpairConfirmation = true
                            }
                        }
                    } else {
                        // The native pairing screen, for the link the web
                        // page shows when the browser could not open it.
                        Button("Paste Pairing Link…") { showPairingSheet = true }
                        Spacer()
                    }
                }
            }

            if let message = viewModel.statusMessage {
                Section {
                    Text(message)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showPairingSheet) {
            PushPairingView(initialParams: nil)
                .environment(\.theme, themeManager.palette)
        }
        .onReceive(NotificationCenter.default.publisher(for: .kyPostPaired)) { _ in
            viewModel.pairingDidChange()
        }
        .confirmationDialog(
            "Unpair this device?",
            isPresented: $showUnpairConfirmation,
            titleVisibility: .visible
        ) {
            Button("Unpair", role: .destructive) {
                Task { await viewModel.unpair() }
            }
            Button("Unpair and Remove Contacts", role: .destructive) {
                Task { await viewModel.unpair(removingContacts: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the device from your account's paired devices on the server and clears its local pairing and certificate pin. To pair again, open a new pairing link from \(Brand.name) on the web.\n\n\(UnpairContactsNote.text(unsynced: viewModel.unsyncedContactChanges))")
        }
    }
}

// MARK: - Appearance

private struct AppearancePane: View {
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: Binding(
                    get: { themeManager.mode },
                    set: { themeManager.setMode($0) }
                )) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Text("System follows the Mac's light or dark setting.")
            }

            Section {
                ForEach(AppTheme.pairs) { pair in
                    Button {
                        themeManager.setPair(pair)
                    } label: {
                        HStack(spacing: 10) {
                            ThemePairPreview(pair: pair)
                            Text(pair.name)
                            Spacer()
                            if themeManager.pair.id == pair.id {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(themeManager.palette.accent)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(themeManager.pair.id == pair.id ? .isSelected : [])
                }
            } header: {
                Text("Theme")
            } footer: {
                Text("Each theme has a light and a dark half. Themes are shared with the web and Android apps.")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Keywords

private struct KeywordsPane: View {
    let viewModel: SettingsViewModel

    var body: some View {
        List {
            if viewModel.keywordSettings.isEmpty {
                Section {
                    Text("No keywords yet — they appear after your first inbox refresh.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(viewModel.keywordSettings) { setting in
                        Toggle(
                            setting.name,
                            isOn: Binding(
                                get: { setting.visible },
                                set: { viewModel.setKeywordVisible($0, for: setting.name) }
                            )
                        )
                    }
                    .onMove(perform: viewModel.moveKeywords)
                } header: {
                    Text("Inbox Tabs")
                } footer: {
                    Text("Drag a keyword row to set its Inbox tab order. Hidden keywords stay on emails but don't get a sidebar tab.")
                }
            }
        }
        .listStyle(.inset)
        .task { await viewModel.loadKeywordSettings() }
    }
}

// MARK: - Contacts

// MARK: - Encryption

/// "My QR Code" only. Scanning someone else's key starts from the contact
/// list, where the contact to attach it to already is.
private struct EncryptionPane: View {
    var body: some View {
        MyPgpQrCodeView()
    }
}

// MARK: - Security

private struct SecurityPane: View {
    var body: some View {
        Form {
            SecuritySettingsContent()
        }
        .formStyle(.grouped)
    }
}

// MARK: - Contacts

private struct ContactsPane: View {
    @Bindable var viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $viewModel.exportContactsToSystem) {
                    Text("Sync contacts with Apple Contacts")
                    Text(viewModel.contactSyncStatus)
                }
                if viewModel.contactsExportDenied {
                    HStack {
                        Text("Contacts access is denied for \(Brand.name).")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open System Settings") {
                            viewModel.openContactsPrivacySettings()
                        }
                    }
                }
            } footer: {
                Text("Contacts sync both ways: cards you add in Apple Contacts after you agree are sent to your \(Brand.name) server, matching contacts (same email) are linked instead of duplicated, and only cards created or imported by \(Brand.name) are ever updated or removed.")
            }

            if viewModel.exportContactsToSystem || viewModel.hasExportedContacts {
                Section {
                    HStack {
                        if viewModel.exportContactsToSystem {
                            Button("Re-export Missing Contacts") {
                                Task { await viewModel.reexportMissingContacts() }
                            }
                        }
                        Spacer()
                        if viewModel.hasExportedContacts {
                            Button("Remove Exported Contacts", role: .destructive) {
                                Task { await viewModel.removeExportedContacts() }
                            }
                        }
                    }
                } footer: {
                    Text("Re-export recreates cards that were removed from Apple Contacts outside \(Brand.name).")
                }
            }

            if let message = viewModel.statusMessage {
                Section {
                    Text(message)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { viewModel.refreshContactsExportState() }
        .contactSyncPrompts(viewModel)
    }
}

// MARK: - Notifications

private struct NotificationsPane: View {
    @Bindable var viewModel: SettingsViewModel
    @State private var history = NotificationHistoryViewModel(
        repository: SingletonGraph.shared.pushRepository,
        pushSettingsStore: SingletonGraph.shared.pushSettingsStore
    )

    var body: some View {
        Form {
            Section {
                Toggle("Show system notifications", isOn: $viewModel.systemNotificationsEnabled)
                LabeledContent("Delivery Mode", value: viewModel.deliveryMode)
            } footer: {
                Text("In Pull mode this Mac checks for notifications every 90 seconds while running. In Push mode it checks the server itself if no push has arrived for three hours.")
            }

            Section {
                HStack {
                    Button("Fix Notifications") {
                        Task { await viewModel.repairNotifications() }
                    }
                    .disabled(viewModel.isRepairingNotifications)
                    Spacer()
                }
            } footer: {
                Text("Checks notification permission, refreshes this Mac's push token, and re-registers it with the server. If the server no longer accepts the pairing, re-pair from the web app.")
            }

            if let message = viewModel.statusMessage {
                Section {
                    Text(message)
                        .foregroundStyle(.secondary)
                }
            }

            NotificationHistorySections(viewModel: history)
        }
        .formStyle(.grouped)
        .task { await history.load() }
    }
}
#endif
