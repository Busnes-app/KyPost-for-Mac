//
//  SettingsView.swift
//  KyPost
//
//  iOS settings: relay pairing status, theme, keywords, notifications, about.
//  macOS uses MacPreferencesView (native Settings window) instead.
//

import SwiftUI

struct SettingsView: View {
    @Environment(\.theme) private var theme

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
#if os(iOS)
    @Environment(KeyringSignInCoordinator.self) private var keyringSignIn
#endif
    @State private var showPairingSheet = false
    @State private var showUnpairConfirmation = false

    var body: some View {
        Form {
            Section("Connection") {
                if let pairing = viewModel.pairingDisplay {
                    LabeledContent("Connected via", value: pairing.serverHost)
                    if let account = pairing.account {
                        LabeledContent("Account") {
                            Text(account).font(AppFont.mono(12))
                        }
                    }
                    if let deviceId = pairing.deviceId {
                        LabeledContent("Device ID") {
                            Text(deviceId).font(AppFont.mono(12))
                        }
                    }
                    HStack {
                        StatusBadgeView(label: "Paired", isActive: true)
                        Spacer()
                    }
                    Button("Test Connection") {
                        Task { await viewModel.testConnection() }
                    }
                    .buttonStyle(SecondaryButtonStyle())
#if os(iOS)
                    if pairing.signedIn {
                        MissingMailKeyRows()
                        KrotriSignInRows(signedIn: true)
                    } else {
                        repairButton
                    }
#else
                    repairButton
#endif
                    Button("Remove Pairing") {
                        Task {
                            await viewModel.prepareUnpair()
                            showUnpairConfirmation = true
                        }
                    }
                        .buttonStyle(DangerButtonStyle())
                } else {
                    HStack {
                        StatusBadgeView(label: "Not paired", isActive: false)
                        Spacer()
                    }
                    Text(connectHint)
                        .font(AppFont.ui(13))
                        .foregroundStyle(theme.secondaryInk)
#if os(iOS)
                    if keyringSignIn.isOffered {
                        KrotriSignInRows(signedIn: false)
                        Button("Pair Device") { showPairingSheet = true }
                            .buttonStyle(SecondaryButtonStyle())
                            .disabled(keyringSignIn.isWorking)
                    } else {
                        pairButton
                    }
#else
                    pairButton
#endif
                }
            }
            .listRowBackground(theme.panel)

            Section("Appearance") {
                NavigationLink {
                    ThemesView()
                } label: {
                    LabeledContent("Theme") {
                        ThemeNameLabel()
                    }
                }
            }
            .listRowBackground(theme.panel)

            Section("Keywords") {
                NavigationLink("Keyword Settings") {
                    KeywordSettingsView(viewModel: viewModel)
                }
            }
            .listRowBackground(theme.panel)

            Section("Compose") {
                NavigationLink("Signature") {
                    SignatureSettingsView()
                }
            }
            .listRowBackground(theme.panel)

            Section {
                Toggle("Enable system notifications", isOn: $viewModel.systemNotificationsEnabled)
                LabeledContent("Delivery Mode", value: viewModel.deliveryMode)
                NavigationLink("Notification History") {
                    NotificationHistoryView()
                }
                Button("Fix Notifications") {
                    Task { await viewModel.repairNotifications() }
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(viewModel.isRepairingNotifications)
            } header: {
                Text("Notifications")
            } footer: {
                Text("Checks notification permission, refreshes this device's push token, and re-registers it with the server.")
            }
            .listRowBackground(theme.panel)

            Section("Security") {
                NavigationLink("Security Settings") {
                    SecuritySettingsView()
                }
            }
            .listRowBackground(theme.panel)

            Section {
                Toggle(isOn: $viewModel.exportContactsToSystem) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sync with Apple Contacts")
                        Text(viewModel.contactSyncStatus)
                            .font(AppFont.ui(13))
                            .foregroundStyle(theme.secondaryInk)
                    }
                }
                if viewModel.contactsExportDenied {
                    Text("Contacts access is denied for \(Brand.name).")
                        .font(AppFont.ui(13))
                        .foregroundStyle(theme.secondaryInk)
                    Button("Open Settings") { viewModel.openContactsPrivacySettings() }
                        .buttonStyle(SecondaryButtonStyle())
                }
                if viewModel.exportContactsToSystem {
                    Button("Re-export Missing Contacts") {
                        Task { await viewModel.reexportMissingContacts() }
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }
                if viewModel.hasExportedContacts {
                    Button("Remove Exported Contacts") {
                        Task { await viewModel.removeExportedContacts() }
                    }
                        .buttonStyle(DangerButtonStyle())
                }
            } header: {
                Text("Contacts")
            } footer: {
                Text("Contacts sync both ways: cards you add in Apple Contacts after you agree are sent to your \(Brand.name) server, matching contacts (same email) are linked instead of duplicated, and only cards created or imported by \(Brand.name) are ever updated or removed.")
            }
            .listRowBackground(theme.panel)

            Section {
                NavigationLink("My QR Code") {
                    MyPgpQrCodeView()
                }
            } header: {
                Text("Encryption")
            } footer: {
                Text("Show your public key as a QR code for someone to scan in person. To add someone else's key, use Scan Contact Key on the Contacts screen.")
            }
            .listRowBackground(theme.panel)

            Section("About") {
                NavigationLink("About") {
                    AboutView()
                }
            }
            .listRowBackground(theme.panel)

            if let message = viewModel.statusMessage {
                Section {
                    Text(message)
                        .font(AppFont.ui(13))
                        .foregroundStyle(theme.ink)
                }
                .listRowBackground(theme.panel)
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.bg)
        .navigationTitle("Settings")
        .onAppear { viewModel.refreshContactsExportState() }
        .sheet(isPresented: $showPairingSheet) {
            PushPairingView(initialParams: nil)
                .environment(\.theme, theme)
        }
        .onReceive(NotificationCenter.default.publisher(for: .kyPostPaired)) { _ in
            viewModel.pairingDidChange()
        }
        .contactSyncPrompts(viewModel)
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
            Text("This removes the device from your account's paired devices on the server and clears its local pairing. \(viewModel.pairingDisplay?.signedIn == true ? "You'll need to sign in" : "You'll need to scan a new QR code or pass a new link to pair") again.\n\n\(UnpairContactsNote.text(unsynced: viewModel.unsyncedContactChanges))")
        }
    }
}

private extension SettingsView {
    var connectHint: String {
#if os(iOS)
        if keyringSignIn.isOffered {
            return "Sign in to load mail, or pair this device if you have your own server."
        }
#endif
        return "Pair this device with your \(Brand.name) account to load mail."
    }

    var pairButton: some View {
        Button("Pair Device") { showPairingSheet = true }
            .buttonStyle(PrimaryButtonStyle())
    }

    var repairButton: some View {
        Button("Re-pair Device") { showPairingSheet = true }
            .buttonStyle(SecondaryButtonStyle())
    }
}

/// Small helper so the settings row shows the live theme and mode.
private struct ThemeNameLabel: View {
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        Text("\(themeManager.pair.name), \(themeManager.mode.title)")
    }
}
