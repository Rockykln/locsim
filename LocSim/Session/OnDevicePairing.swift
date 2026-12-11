import BackgroundTasks
import Foundation
import UIKit

/// Pairs this iPhone with LocSim without a computer (iOS 27): LocSim is listed in Settings >
/// Privacy & Security > Developer Mode, the user confirms with the passcode and LocSim's code, and
/// the new pairing file is stored.
@MainActor
final class OnDevicePairing: ObservableObject {
    enum Phase: Equatable {
        case idle
        case starting
        /// Listed in Settings, waiting for the user there.
        case listed
        case connected
        case code(String)
        case paired
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    /// Settings lists computers to pair with from iOS 27 on.
    static var isSupported: Bool {
        if #available(iOS 27, *) { return true }
        return false
    }

    /// LocSim stays listed this long, then stops on its own.
    static let window: TimeInterval = 300

    var isBusy: Bool {
        switch phase {
        case .starting, .listed, .connected, .code: return true
        case .idle, .paired, .failed: return false
        }
    }

    private var host: PairableHost?
    private var hold: BackgroundHold?
    private var timer: Task<Void, Never>?
    private var timedOut = false
    private var stoppedInBackground = false
    private static let codeNotification = "pairingCode"

    /// `store` saves the new file and returns the error to show, if any; `note` writes to the debug log.
    func start(store: @escaping @MainActor (Data) -> String?, note: @escaping @MainActor (String) -> Void) {
        guard !isBusy else { return }
        phase = .starting
        timedOut = false
        stoppedInBackground = false
        Notifier.askOnce()
        let host = PairableHost()
        self.host = host
        let hold = BackgroundHold(
            title: String(localized: "Pairing with LocSim"),
            subtitle: String(localized: "Settings > Privacy & Security > Developer Mode")
        ) { [weak self] in
            note("background time ended")
            self?.stoppedInBackground = true
            self?.cancel()
        }
        hold.begin()
        self.hold = hold
        note("started (\(hold.kind))")
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.window))
            guard !Task.isCancelled, let self, self.host === host, self.isBusy else { return }
            self.timedOut = true
            note("window ended")
            host.cancel()
        }

        // Holds self until the run ends: at most the window, or less after cancel().
        let thread = Thread {
            let result = Result {
                try host.run { event in
                    Task { @MainActor in self.handle(event, from: host, note: note) }
                }
            }
            Task { @MainActor in self.finish(result, from: host, store: store, note: note) }
        }
        thread.name = "com.rockykln.locsim.pairing"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Stops listing LocSim in Settings.
    func cancel() {
        host?.cancel()
    }

    /// Back to the start after a result was shown.
    func reset() {
        guard !isBusy else { return }
        phase = .idle
    }

    private func handle(_ event: PairableHost.Event, from host: PairableHost, note: @MainActor (String) -> Void) {
        guard self.host === host else { return }
        switch event {
        case .listed:
            if phase == .starting { phase = .listed }
            note("listed in Settings")
        case .connected:
            phase = .connected
            note("Settings connected")
        case .code(let code):
            phase = .code(code)
            hold?.update(subtitle: String(localized: "Code: \(code)"))
            // Seen as a banner over Settings, where the code is typed.
            Notifier.post(Self.codeNotification, title: String(localized: "LocSim Pairing Code"),
                          body: String(localized: "Enter \(code) in Settings."))
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            note("code shown")
        }
    }

    private func finish(
        _ result: Result<Data, Error>, from host: PairableHost,
        store: @MainActor (Data) -> String?, note: @MainActor (String) -> Void
    ) {
        guard self.host === host else { return }
        self.host = nil
        timer?.cancel()
        timer = nil
        let codeID = Self.codeNotification
        Notifier.withCenter { $0.removeDeliveredNotifications(withIdentifiers: [codeID]) }
        switch result {
        case .success(let data):
            if let error = store(data) {
                phase = .failed(error)
                hold?.end(success: false)
            } else {
                phase = .paired
                hold?.end(success: true)
                note("paired")
            }
        case .failure(let error):
            hold?.end(success: false)
            if error is CancellationError {
                if timedOut {
                    phase = .failed(String(localized: "LocSim was listed for 5 minutes. Start again when you are ready."))
                } else if stoppedInBackground {
                    phase = .failed(String(localized: "iOS stopped LocSim in the background. Start again and enter the code soon after."))
                } else {
                    phase = .idle
                }
                note(timedOut ? "ended after the window" : stoppedInBackground ? "stopped in the background" : "cancelled")
            } else if let deviceError = error as? DeviceError, deviceError.kind == .localNetwork {
                phase = .failed(String(localized: "LocSim needs Local Network access to be listed in Settings. Turn it on in Settings > Privacy & Security > Local Network."))
                note(deviceError.message)
            } else {
                phase = .failed(String(localized: "Pairing did not finish. Check the code and try again."))
                note((error as? DeviceError)?.message ?? error.localizedDescription)
            }
        }
        hold = nil
    }
}

/// Keeps LocSim running while the user is in Settings. From iOS 26 a continued processing task,
/// which iOS shows with its progress and the user can stop; before that, the short background time.
@MainActor
private final class BackgroundHold {
    private let title: String
    private var subtitle: String
    private let onExpire: () -> Void
    private var taskID = UIBackgroundTaskIdentifier.invalid
    private var continued: AnyObject?
    private var ticker: Task<Void, Never>?
    private(set) var kind = "none"

    // Info.plist permits "com.rockykln.locsim.pairing.*"; each run registers its own identifier,
    // as iOS does not match one handler to all of them.
    private static let prefix = "com.rockykln.locsim.pairing."

    init(title: String, subtitle: String, onExpire: @escaping () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.onExpire = onExpire
    }

    func begin() {
        // The short background time too: iOS may start the continued task late or not at all.
        taskID = UIApplication.shared.beginBackgroundTask(withName: "pairing") { [weak self] in
            guard let self else { return }
            if self.continued != nil { self.endShortTask() } else { self.expire() }
        }
        kind = "background task"
        if #available(iOS 26, *), beginContinued() { return }
    }

    private func endShortTask() {
        guard taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
        taskID = .invalid
    }

    func update(subtitle: String) {
        self.subtitle = subtitle
        if #available(iOS 26, *), let task = continued as? BGContinuedProcessingTask {
            task.updateTitle(title, subtitle: subtitle)
        }
    }

    func end(success: Bool) {
        ticker?.cancel()
        ticker = nil
        if #available(iOS 26, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.setTaskCompleted(success: success)
        }
        continued = nil
        endShortTask()
    }

    private func expire() {
        end(success: false)
        onExpire()
    }

    @available(iOS 26, *)
    private func beginContinued() -> Bool {
        let identifier = Self.prefix + UUID().uuidString
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else { return }
                guard let self, self.kind == "continued processing" else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.run(task)
            }
        }
        guard registered else { return false }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        // Now or not at all: the user is about to switch to Settings.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            return false
        }
        kind = "continued processing"
        return true
    }

    @available(iOS 26, *)
    private func run(_ task: BGContinuedProcessingTask) {
        continued = task
        task.updateTitle(title, subtitle: subtitle)
        task.expirationHandler = { [weak self] in
            Task { @MainActor [weak self] in self?.expire() }
        }
        // The progress is the time LocSim stays listed.
        let total = Int64(OnDevicePairing.window)
        task.progress.totalUnitCount = total
        task.progress.completedUnitCount = 0
        let start = Date()
        ticker = Task { [weak task] in
            while !Task.isCancelled, let task {
                let elapsed = Int64(Date().timeIntervalSince(start))
                task.progress.completedUnitCount = min(elapsed, total - 1)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
