import SwiftUI
@preconcurrency import UserNotifications

/// iOS 27: pairs this iPhone with LocSim in Settings, without a computer.
struct PairOnDeviceView: View {
    @EnvironmentObject private var session: SimulationSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var pairing = OnDevicePairing()
    @State private var confirmReplace = false
    @State private var notificationsOff = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("You confirm in Settings with your passcode and a code from LocSim.")
                        .foregroundStyle(.secondary)
                }
                Section {
                    TileRow(symbol: "hammer.fill", color: .gray, title: "Enable Developer Mode",
                            text: "Settings > Privacy & Security > Developer Mode. Turn it on and let the iPhone restart, then confirm and enter your passcode. If the switch is missing, the iPhone needs a computer once to make it appear.") {
                        Link(destination: AppLinks.developerModeGuide) {
                            Label("Open Setup Guide", systemImage: "arrow.up.right")
                        }
                    }
                }
                Section {
                    StepRow(number: 1, title: "Start pairing",
                            text: "LocSim is then listed in Settings for 5 minutes. Allow notifications and local network access when asked.",
                            done: stepsDone >= 1)
                    StepRow(number: 2, title: "Open Settings",
                            text: "Privacy & Security > Developer Mode. Tap LocSim and confirm.",
                            done: stepsDone >= 2)
                    StepRow(number: 3, title: "Enter the codes",
                            text: "First your passcode, then the 6-digit code from LocSim. It appears as a notification and on this screen.",
                            done: stepsDone >= 3)
                } footer: {
                    Text("If the pairing file stops working, for example after an iOS update, pair again.")
                }
                if notificationsOff {
                    Section {
                        Label("Notifications for LocSim are off, so the code does not appear over Settings. Turn them on, or come back to LocSim to read the code.",
                              systemImage: "bell.slash")
                        Button("Notification Settings") {
                            if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                        }
                    }
                }
                if pairing.phase != .idle {
                    Section {
                        status
                    }
                }
            }
            .navigationTitle("Pair on This iPhone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .safeAreaInset(edge: .bottom) {
                primaryButton
                    .padding()
            }
            .alert("Replace the pairing file?", isPresented: $confirmReplace) {
                Button("Start Pairing", role: .destructive) { start() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(session.pairingInUse
                     ? String(localized: "The current pairing file is replaced when pairing is done, and the running simulation stops.")
                     : String(localized: "The current pairing file is replaced when pairing is done."))
            }
        }
        // Leaving the screen ends the listing in Settings.
        .onDisappear { pairing.cancel() }
        .task { await readNotificationSetting() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await readNotificationSetting() } }
        }
        .onChange(of: pairing.phase) { _, phase in
            // After the question iOS asks on the first start.
            if phase == .listed { Task { await readNotificationSetting() } }
            let text: String
            switch phase {
            case .code(let code):
                text = String(localized: "Enter \(code.map(String.init).joined(separator: " ")) in Settings.")
            case .paired: text = String(localized: "Paired. The pairing file is stored.")
            case .failed(let message): text = message
            default: return
            }
            AccessibilityNotification.Announcement(text).post()
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        if pairing.isBusy {
            Button {
                pairing.cancel()
            } label: {
                Text("Stop Pairing")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        } else if pairing.phase == .paired {
            Button {
                dismiss()
            } label: {
                Text("Done")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .primaryButton()
        } else {
            Button {
                // The old file goes only once the new one exists, but it may be the one that works.
                if PairingStore.exists || session.pairingInUse { confirmReplace = true } else { start() }
            } label: {
                Text(pairing.phase == .idle ? String(localized: "Start Pairing") : String(localized: "Try Again"))
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .primaryButton()
        }
    }

    @ViewBuilder
    private var status: some View {
        switch pairing.phase {
        case .idle:
            EmptyView()
        case .starting:
            waiting("Starting…")
        case .listed:
            waiting("Waiting for Settings. Open Settings > Privacy & Security > Developer Mode and tap LocSim.")
        case .connected:
            waiting("Connected. The code follows.")
        case .code(let code):
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: code)
                    .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                    .tracking(6)
                    .textSelection(.enabled)
                    .accessibilityLabel(code.map(String.init).joined(separator: " "))
                Text("Enter this code in Settings.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        case .paired:
            Label {
                Text("Paired. The pairing file is stored.")
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            PairingCheckRow(announces: false) {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Check Pairing File")
                        PairingCheckResult()
                    }
                } icon: {
                    Image(systemName: "checkmark.shield")
                }
            }
        case .failed(let message):
            Label {
                Text(message)
            } icon: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            }
        }
    }

    private func waiting(_ text: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            ProgressView()
            Text(text)
        }
    }

    /// The code reaches Settings as a notification; without it the user has to switch back.
    private func readNotificationSetting() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let status = settings.authorizationStatus
        notificationsOff = status == .denied || (status != .notDetermined && settings.alertSetting == .disabled)
    }

    private func start() {
        pairing.start(
            store: { session.storeCreatedPairing($0) },
            note: { session.notePairing($0) })
    }

    /// The steps turn green as Settings gets there: listed, then connected, then paired.
    private var stepsDone: Int {
        switch pairing.phase {
        case .idle, .starting, .failed: return 0
        case .listed: return 1
        case .connected, .code: return 2
        case .paired: return 3
        }
    }
}
