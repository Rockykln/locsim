import SwiftUI
import UniformTypeIdentifiers

/// Setup steps, shown on launch until a pairing file is imported and from Settings.
struct WelcomeView: View {
    @EnvironmentObject private var session: SimulationSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var importing = false
    @State private var pairOnDevice = false
    // Read in onAppear: an initial value here would touch the disk every time the parent redraws.
    @State private var notes = PairingNotes()
    @State private var appeared = false
    @State private var vpnReady = false
    @State private var autoChecked = false
    /// Opened from Settings rather than on first launch.
    var fromSettings = false

    private var hasPairing: Bool { notes.hasPairing }
    /// A working connection proves the steps before it: Wi-Fi connections allowed, file created.
    private var connects: Bool { hasPairing && session.pairingCheck == .valid }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    // Large titles never wrap, so at accessibility sizes the title moves into the list.
                    if dynamicTypeSize.isAccessibilitySize {
                        Text("Welcome to LocSim")
                            .font(.largeTitle.bold())
                            .accessibilityAddTraits(.isHeader)
                    }
                    if OnDevicePairing.isSupported {
                        Text("A one-time setup, on this iPhone or with a computer and a USB cable.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("A one-time setup with a computer and a USB cable. After that, LocSim works without a computer.")
                            .foregroundStyle(.secondary)
                    }
                }
                if OnDevicePairing.isSupported {
                    Section {
                        pairOnDeviceRow
                    } header: {
                        Text("On This iPhone")
                    }
                }
                Section {
                    StepRow(number: 1, title: "Enable Developer Mode",
                            text: "Settings > Privacy & Security > Developer Mode. If the switch is missing, the setup guide shows how to make it appear.",
                            done: hasPairing && session.developerModeOn == true,
                            failed: hasPairing && session.developerModeOn == false)
                    StepRow(number: 2, title: "Allow connections over Wi-Fi",
                            text: "On the computer, turn on Show this iPhone when on Wi-Fi in Finder or the Apple Devices app.",
                            done: connects)
                    StepRow(number: 3, title: "Create the pairing file", text: "Run the script from the setup guide on a Mac, Windows or Linux computer.", done: hasPairing) {
                        Link(destination: AppLinks.setupGuide) {
                            Label("Open Setup Guide", systemImage: "arrow.up.right")
                        }
                    }
                    StepRow(number: 4, title: "Import the pairing file", text: "The setup script copies it into LocSim. Otherwise, copy it with AirDrop or Finder and import it here.", done: hasPairing) {
                        Button {
                            importing = true
                        } label: {
                            Label(
                                hasPairing ? String(localized: "Replace Pairing File") : String(localized: "Import Pairing File"),
                                systemImage: "square.and.arrow.down")
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if hasPairing {
                        PairingCheckRow {
                            HStack(spacing: 14) {
                                RowTile(symbol: "checkmark.shield.fill", color: .green)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Check Pairing File")
                                    PairingCheckResult()
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                    StepRow(number: 5, title: "Allow the local connection",
                            text: "When you first set a location, iOS asks to add a VPN configuration. LocSim only uses it to reach this iPhone; no traffic leaves the device through it. If another VPN is selected, iOS turns it off. iOS may also ask for location access, so the simulated location holds while LocSim is in the background.",
                            done: vpnReady)
                } header: {
                    if OnDevicePairing.isSupported {
                        Text("With a Computer")
                    }
                } footer: {
                    PairingFooter(notes: notes)
                }
                // Not from Settings: the preview would start behind the Settings sheet that stays open.
                if !hasPairing, !fromSettings {
                    Section {
                        Button {
                            session.startPreview()
                            dismiss()
                        } label: {
                            Label("Try Without a Device", systemImage: "eye")
                        }
                    } footer: {
                        Text("Explore the map, search and favorites without any setup. The location of this iPhone does not change.")
                    }
                }
                Section {
                    Link(destination: AppLinks.discussions) {
                        Label("Ask a Question", systemImage: "arrow.up.right")
                    }
                } footer: {
                    Text("Need help? Ask in GitHub Discussions, in any language.")
                }
            }
            .navigationTitle(dynamicTypeSize.isAccessibilitySize ? Text(verbatim: "") : Text("Welcome to LocSim"))
            .navigationBarTitleDisplayMode(dynamicTypeSize.isAccessibilitySize ? .inline : .large)
            .safeAreaInset(edge: .bottom) {
                Button {
                    dismiss()
                } label: {
                    (hasPairing ? (fromSettings ? Text("Done") : Text("Get Started")) : Text("Later"))
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .primaryButton()
                .padding()
            }
            .pairingImporter(isPresented: $importing, notes: $notes)
            .sheet(isPresented: $pairOnDevice, onDismiss: readPairing) {
                PairOnDeviceView().environmentObject(session)
            }
            // The setup script copies the file in over USB while this screen is open.
            .task(id: hasPairing) {
                while !hasPairing {
                    // A cancelled task stops here; otherwise it would report the same file twice.
                    do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                    guard scenePhase == .active else { continue }
                    readPairing()
                }
            }
            .onAppear(perform: readPairing)
            // Picks up a file copied through the Files tab while the app was in the background.
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                readPairing()
            }
            // Read again after a check, which may have added the configuration, and on return
            // from Settings, where it may have been deleted.
            .task(id: "\(session.pairingCheck)-\(scenePhase)") {
                vpnReady = await session.hasVPNConfiguration()
            }
            // Once per opening: the steps a check can confirm get their checkmarks without a tap.
            .task(id: hasPairing) {
                guard hasPairing, !autoChecked else { return }
                autoChecked = true
                guard session.pairingCheck != .checking,
                      !(session.pairingCheck == .valid && session.developerModeOn == true) else { return }
                // Only without the iOS prompt for the VPN configuration, which step 5 announces for the first Set.
                guard await session.hasVPNConfiguration() else { return }
                await session.checkPairing()
            }
        }
    }

    /// Takes in a file the setup script dropped into Documents and shows the current state.
    private func readPairing() {
        let adopted = session.adoptDroppedPairing()
        let had = notes.hasPairing
        let wasRejected = notes.rejectedDrop
        let wasLockdown = notes.lockdownDrop
        notes.refresh()
        // A file taken in replaces whatever an earlier import failed with.
        if adopted { notes.message = nil }
        // A file the setup script copied in over USB: the checkmark alone is not announced, and
        // neither is the footer for a file that could not be used.
        if appeared, !had, notes.hasPairing {
            AccessibilityNotification.Announcement(String(localized: "Pairing file imported")).post()
        } else if appeared, !wasRejected, notes.rejectedDrop {
            AccessibilityNotification.Announcement(
                String(localized: "The pairing file was not valid and has been removed. Run the setup script again.")).post()
        } else if appeared, !wasLockdown, notes.lockdownDrop, !notes.hasPairing {
            AccessibilityNotification.Announcement(
                String(localized: "This is a lockdown pairing file. LocSim needs the RPPairing file from the setup script.")).post()
        }
        appeared = true
    }

    /// iOS 27: the way without a computer, as a row like the steps; the whole row opens it.
    private var pairOnDeviceRow: some View {
        Button {
            pairOnDevice = true
        } label: {
            HStack(alignment: .top, spacing: 14) {
                RowTile(symbol: "iphone.radiowaves.left.and.right", color: .blue)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(hasPairing ? String(localized: "Pair Again on This iPhone") : String(localized: "Pair on This iPhone"))
                        .font(.headline)
                    Text("You confirm in Settings > Privacy & Security > Developer Mode. To use a computer instead, follow the steps below.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 4)
        }
        // On the button: set inside its label, .primary and .secondary are shades of the tint.
        .foregroundStyle(.primary)
    }
}

/// Tries the pairing file against the device. The title puts PairingCheckResult under its text;
/// the row ends in the state of the check, where the spinner turns while it runs.
struct PairingCheckRow<Title: View>: View {
    @EnvironmentObject private var session: SimulationSession
    /// Off while another row for the same check is on screen.
    var announces = true
    @ViewBuilder let title: () -> Title
    @State private var vpnNotice = false

    var body: some View {
        Button {
            // The check starts the local connection, which may add the VPN configuration for the first time.
            Task {
                if await session.needsVPNNotice() { vpnNotice = true } else { await session.checkPairing() }
            }
        } label: {
            HStack(spacing: 8) {
                title()
                Spacer(minLength: 8)
                status
            }
        }
        .disabled(session.state == .connecting || session.state.isReconnecting || session.pairingCheck == .checking)
        .alert(AppError(DeviceError(.vpnNotice, "")).title, isPresented: $vpnNotice) {
            // Only Continue: a notice before a system prompt must lead to it (guideline 5.1.1).
            // The prompt itself can be declined.
            Button("Continue") {
                session.acceptVPNNotice()
                Task { await session.checkPairing() }
            }
        } message: {
            Text(AppError(DeviceError(.vpnNotice, "")).message)
        }
        .onChange(of: session.pairingCheck) { _, check in
            guard announces else { return }
            let text: String
            switch check {
            case .valid: text = String(localized: "The pairing file works with this device.")
            case .rejected(let error), .unreachable(let error): text = error.title
            default: return
            }
            AccessibilityNotification.Announcement(text).post()
        }
    }

    // The text under the title says the same, so VoiceOver skips the symbol.
    @ViewBuilder
    private var status: some View {
        switch session.pairingCheck {
        case .notChecked:
            EmptyView()
        case .checking:
            ProgressView()
        case .valid:
            statusSymbol("checkmark.circle.fill", .green)
        case .rejected:
            statusSymbol("xmark.circle.fill", .red)
        case .unreachable:
            statusSymbol("exclamationmark.triangle.fill", .orange)
        }
    }

    private func statusSymbol(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol)
            .imageScale(.large)
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }
}

/// The result of the last check, under the title of a PairingCheckRow.
struct PairingCheckResult: View {
    @EnvironmentObject private var session: SimulationSession

    var body: some View {
        if let text {
            Text(text)
                .font(.subheadline)
                // Gray also inside a tinted button, where .secondary would be a paler tint.
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var text: String? {
        switch session.pairingCheck {
        case .notChecked, .checking:
            return nil
        case .valid:
            return String(localized: "The pairing file works with this device.")
        case .rejected(let error):
            return error.messageWithCode
        case .unreachable(let error) where [AppError.otherVPNCode, "LS-202", "LS-205", "LS-208", AppError.vpnNoticeCode]
            .contains(error.code):
            // These have one clear fix, which the general text below would not name. With the
            // title: "LocSim's local connection replaces it" needs "Another VPN is selected".
            return error.summary
        case .unreachable(let error):
            return String(localized: "Could not check. Allow the local connection, join a Wi-Fi network and try again. (\(error.code))")
        }
    }
}

/// The state of the pairing file as both the setup steps and Settings show it.
/// Copied from PairingStore, which is not observed, so the footer redraws when it changes.
struct PairingNotes {
    var hasPairing = false
    var rejectedDrop = false
    var lockdownDrop = false
    var copiesInFiles: [String] = []
    /// The error of the last import from Files.
    var message: String?
    /// A file picked in Files was imported; it stays where it was.
    var pickedFile = false

    mutating func refresh() {
        let had = hasPairing
        hasPairing = PairingStore.exists
        rejectedDrop = PairingStore.rejectedDrop
        lockdownDrop = PairingStore.lockdownDrop
        copiesInFiles = PairingStore.copiesInDocuments
        // An import error no longer applies once a file arrived or was removed another way.
        if hasPairing != had { message = nil }
        if !hasPairing { pickedFile = false }
    }
}

/// Hints about the pairing file, the same in the setup steps and in Settings.
struct PairingFooter: View {
    let notes: PairingNotes
    var fallback: LocalizedStringKey?

    var body: some View {
        if let message = notes.message {
            ErrorFooter(message)
        } else if notes.rejectedDrop {
            ErrorFooter(String(localized: "The pairing file was not valid and has been removed. Run the setup script again."))
        } else if notes.lockdownDrop, !notes.hasPairing {
            // Kept: it may be the user's own file for another tool.
            ErrorFooter(String(localized: "This is a lockdown pairing file. LocSim needs the RPPairing file from the setup script."))
        } else if !notes.copiesInFiles.isEmpty {
            // Never deleted by LocSim: they may be the user's own copies. Orange text would be too faint.
            let names = notes.copiesInFiles.formatted(.list(type: .and))
            Label {
                if notes.copiesInFiles.count == 1 {
                    Text("A pairing file is still in LocSim's folder in Files: \(names). It contains a key for this device and is part of device backups. Delete it there if you no longer need it.")
                } else {
                    Text("Pairing files are still in LocSim's folder in Files: \(names). They contain a key for this device and are part of device backups. Delete them there if you no longer need them.")
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        } else if notes.pickedFile {
            Text("The file you picked stays where it was. It contains a key for this device; delete it if it is in iCloud Drive or another shared place.")
        } else if let fallback {
            Text(fallback)
        }
    }
}

extension View {
    /// Picks a pairing file in Files and imports it. While a location may be simulated, the
    /// import waits for a confirmation, as removing the file does: it ends the simulation.
    func pairingImporter(isPresented: Binding<Bool>, notes: Binding<PairingNotes>) -> some View {
        modifier(PairingImporter(isPresented: isPresented, notes: notes))
    }
}

private struct PairingImporter: ViewModifier {
    @EnvironmentObject private var session: SimulationSession
    @Binding var isPresented: Bool
    @Binding var notes: PairingNotes
    @State private var pending: URL?

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $isPresented, allowedContentTypes: [.propertyList, .xml, .data]) { result in
                if case .success(let url) = result, session.pairingInUse {
                    // After the picker has gone: a dialog asked for while it closes may not appear.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(400))
                        pending = url
                    }
                } else {
                    finish(result)
                }
            }
            .alert(
                "Replace the pairing file?",
                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                presenting: pending
            ) { url in
                Button("Replace Pairing File", role: .destructive) {
                    finish(.success(url))
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("A running simulation stops.")
            }
    }

    private func finish(_ result: Result<URL, Error>) {
        let error = session.importPairing(result)
        notes.refresh()
        notes.message = error
        notes.pickedFile = error == nil
        // Shown below the button, where VoiceOver would not find it on its own.
        AccessibilityNotification.Announcement(error ?? String(localized: "Pairing file imported")).post()
    }
}
