import Foundation
import UIKit
@preconcurrency import UserNotifications

/// iOS can take its time zone from the location, so a simulated place in another time zone moves
/// the clock too, most noticeably offline. Only Settings > Privacy & Security > Location Services
/// > System Services > Setting Time Zone prevents it, and apps cannot open that page.
///
/// While a location is simulated this keeps the real time zone. When the device's time zone
/// changes, the map shows a notice, and in the background a notification says the same once.
@MainActor
final class TimeZoneWatch: ObservableObject {
    static let shared = TimeZoneWatch()

    /// The time zone the device moved to, while it differs from the real one.
    @Published private(set) var changedTo: TimeZone?
    /// Hidden until the next simulation once the person dismissed it.
    @Published private(set) var dismissed = false

    private var real: TimeZone?
    // The real zone for a few minutes after a simulation ended: the clock may still be in that
    // place's zone when the next one starts.
    private var recentReal: (zone: TimeZone, until: Date)?
    // Taken when a Set begins: iOS can follow the new place before the Set reports back, and
    // the network time zone of the carrier can then move it back to the real zone.
    private var beforeSet: (zone: TimeZone, at: Date)?
    private var notified = false
    // The zone the notice was hidden or notified for: another zone, from the next place, shows
    // and notifies again, also when that place was set without a Clear in between.
    private var handledZone: String?
    private var observer: NSObjectProtocol?
    private static let notificationID = "timeZoneChanged"
    /// Into the connection log, which Copy Details sends along.
    var log: ((String) -> Void)?

    private init() {
        // Left from an earlier run that iOS ended: nothing is simulated after a launch.
        Self.removeNotification()
    }

    var showsNotice: Bool { changedTo != nil && !dismissed }

    /// A Set begins; while nothing is simulated yet, the time zone now is the real one.
    func setBegins() {
        guard real == nil else { return }
        NSTimeZone.resetSystemTimeZone()
        beforeSet = (TimeZone.current, Date())
    }

    /// A location is simulated now; the time zone at this moment is the real one.
    func started() {
        guard real == nil else { return }
        NSTimeZone.resetSystemTimeZone()
        let source: String
        if let recent = recentReal, Date() < recent.until {
            real = recent.zone
            source = "kept from the last Clear"
        } else if let before = beforeSet, Date().timeIntervalSince(before.at) < 5 * 60 {
            real = before.zone
            source = "taken before the Set"
        } else {
            real = TimeZone.current
            source = "taken now"
        }
        log?("time zone \(real?.identifier ?? "-") counts as real, \(source); now \(TimeZone.current.identifier)")
        recentReal = nil
        beforeSet = nil
        changedTo = nil
        dismissed = false
        notified = false
        handledZone = nil
        observer = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
        // A notification left from an earlier run is outdated; the zone may still differ, though.
        Self.removeNotification()
        check()
        // Quiet notifications need no question; the question comes once the notice is seen.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .provisional]) { _, _ in }
    }

    /// The real location is back, and with it the real time zone.
    func stopped() {
        guard let real else { return }
        recentReal = (real, Date().addingTimeInterval(10 * 60))
        self.real = nil
        changedTo = nil
        handledZone = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        Self.removeNotification()
    }

    private static func removeNotification() {
        let id = notificationID
        Notifier.withCenter { center in
            center.removePendingNotificationRequests(withIdentifiers: [id])
            center.removeDeliveredNotifications(withIdentifiers: [id])
        }
    }

    /// Also run when the app comes to the foreground, in case the change came while suspended.
    func check() {
        guard let real else { return }
        NSTimeZone.resetSystemTimeZone()
        let now = TimeZone.current
        // Only a different time counts: another zone with the same time, e.g. Paris instead of
        // Berlin, leaves the clock as it is.
        guard now.secondsFromGMT() != real.secondsFromGMT() else {
            if changedTo != nil { log?("time zone back to the time of \(real.identifier): \(now.identifier)") }
            changedTo = nil
            // A place in the real zone was the next location: hiding ends, and a later zone shows again.
            dismissed = false
            handledZone = nil
            // Back to the real zone: the notification no longer applies, and a later change notifies again.
            if notified { Self.removeNotification() }
            notified = false
            return
        }
        if changedTo?.identifier != now.identifier {
            log?("time zone changed to \(now.identifier), real \(real.identifier)")
        }
        changedTo = now
        if let handledZone, handledZone != now.identifier {
            dismissed = false
            if notified { Self.removeNotification() }
            notified = false
        }
        handledZone = now.identifier
        // Hidden for this location means no notification either.
        if UIApplication.shared.applicationState != .active, !notified, !dismissed {
            notified = true
            notify(now)
        }
    }

    func dismiss() {
        dismissed = true
    }

    /// Asks for banners once the person has seen the notice in the app, when it is clear why.
    func askForNotifications() {
        Task {
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            guard status == .notDetermined || status == .provisional else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    static func name(of zone: TimeZone) -> String {
        zone.localizedName(for: .generic, locale: .current) ?? zone.identifier
    }

    static func help(for zone: TimeZone) -> String {
        String(localized: "The time zone follows the simulated place and is now \(name(of: zone)). To keep the real time zone, turn off Settings > Privacy & Security > Location Services > System Services > Setting Time Zone.")
    }

    private func notify(_ zone: TimeZone) {
        Notifier.post(Self.notificationID, title: String(localized: "Time Zone Changed"), body: Self.help(for: zone),
                      sound: false)
    }
}
