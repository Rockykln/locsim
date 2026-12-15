import Foundation
import UIKit

/// Asks for an App Store rating once LocSim has been of use a few times. App Store builds only:
/// iOS never shows the prompt in TestFlight, and Xcode builds have a button for it in Debug Info.
/// Only the system prompt, with no question of LocSim's own before it (App Review rule 1.1.7).
/// The counts stay on the device.
@MainActor
final class RatingPrompt: ObservableObject {
    static let shared = RatingPrompt()

    /// Locations set on the device, not in the preview.
    static let setsNeeded = 5
    /// Different days with at least one of them.
    static let daysNeeded = 3
    static let waitAfterFirstUse: TimeInterval = 3 * 24 * 60 * 60

    #if DEBUG || LOCSIM_BETA
    static let isAutomatic = false
    #else
    static let isAutomatic = true
    #endif

    /// Set after a Set that met the conditions; the map shows the prompt if nothing is in the way.
    @Published private(set) var isDue = false

    private let defaults = UserDefaults.standard

    private var sets: Int {
        get { defaults.integer(forKey: SettingsKey.ratingSets) }
        set { defaults.set(newValue, forKey: SettingsKey.ratingSets) }
    }

    /// The last few days with a Set, as yyyy-MM-dd in the local calendar.
    private var days: [String] {
        get { defaults.stringArray(forKey: SettingsKey.ratingDays) ?? [] }
        set { defaults.set(newValue, forKey: SettingsKey.ratingDays) }
    }

    private var firstUse: Date? {
        get { defaults.object(forKey: SettingsKey.ratingFirstUse) as? Date }
        set { defaults.set(newValue, forKey: SettingsKey.ratingFirstUse) }
    }

    /// The app version the prompt was last asked for; iOS also limits it to three times a year.
    private var askedVersion: String? {
        get { defaults.string(forKey: SettingsKey.ratingAskedVersion) }
        set { defaults.set(newValue, forKey: SettingsKey.ratingAskedVersion) }
    }

    private static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    private init() {}

    /// A location was set on the device.
    func noteSet(now: Date = Date()) {
        guard !Demo.isOn else { return }
        sets += 1
        if firstUse == nil { firstUse = now }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: now)
        if !days.contains(today) { days = Array((days + [today]).suffix(Self.daysNeeded)) }
        if Self.isAutomatic, conditionsMet(now: now) { isDue = true }
    }

    private func conditionsMet(now: Date) -> Bool {
        guard let firstUse else { return false }
        return sets >= Self.setsNeeded && days.count >= Self.daysNeeded
            && now.timeIntervalSince(firstUse) >= Self.waitAfterFirstUse && askedVersion != Self.version
    }

    /// The prompt was asked for; iOS decides whether it really appears.
    func asked() {
        askedVersion = Self.version
        isDue = false
    }

    /// Something was in the way; the next Set tries again.
    func postpone() {
        isDue = false
    }

    /// No sheet, alert or menu over the map.
    static var screenIsFree: Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }),
              let root = scene.keyWindow?.rootViewController else { return false }
        return root.presentedViewController == nil
    }

    var debugLine: String {
        let wait = firstUse.map { max(0, Self.waitAfterFirstUse - Date().timeIntervalSince($0)) / 3600 }
        return "rating: \(sets)/\(Self.setsNeeded) sets, \(days.count)/\(Self.daysNeeded) days, "
            + "wait \(wait.map { String(format: "%.0f h", $0) } ?? "-"), asked \(askedVersion ?? "never"), "
            + (Self.isAutomatic ? "automatic" : "button only")
    }
}
