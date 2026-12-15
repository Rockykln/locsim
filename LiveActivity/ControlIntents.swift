import AppIntents
import Foundation

/// Behind the Control Center button: setting a location needs LocSim in the foreground,
/// so the system opens it and runs this in the app's process.
struct SetLastLocationIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Last Location"
    static let description = IntentDescription("Opens LocSim and simulates the last location again.")
    static let openAppWhenRun = true
    // Only for the control; Shortcuts already offers Set Coordinates and Set Location to Favorite.
    static let isDiscoverable = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if LOCSIM_APP
        // Nothing set yet: only open LocSim instead of simulating the default place.
        guard LastCoordinate.isSaved else { return .result() }
        try await LocationIntentRunner.set(LastCoordinate.load(), name: LastCoordinate.loadName())
        #endif
        return .result()
    }
}

/// Behind the Control Center switch. On sets the last location again, which needs LocSim in the
/// foreground; off clears it without opening LocSim. As a Live Activity intent it runs in the
/// app's process, where the connection to the device is.
@available(iOS 26.0, *)
struct ToggleSimulationIntent: SetValueIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Simulated Location"
    static let description = IntentDescription("On simulates the last location again, off restores the real one.")
    // Only for the control; Shortcuts has its own actions to set and clear.
    static let isDiscoverable = false
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Simulated")
    var value: Bool

    @MainActor
    func perform() async throws -> some IntentResult {
        #if LOCSIM_APP
        if value {
            try await continueInForeground(alwaysConfirm: false)
            // Nothing set yet: only open LocSim instead of simulating the default place.
            guard LastCoordinate.isSaved else { return .result() }
            try await LocationIntentRunner.set(LastCoordinate.load(), name: LastCoordinate.loadName())
        } else {
            try await StopSimulationIntent.clear()
        }
        #endif
        return .result()
    }
}
