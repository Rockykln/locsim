import Foundation

/// What the Home Screen widget shows. The app writes it into the shared app group whenever the
/// simulated location or the favorites change; the widget only reads it.
struct WidgetSnapshot: Codable, Equatable {
    struct Place: Codable, Equatable, Identifiable {
        var id: UUID
        var name: String
        var coordinate: String
        /// For VoiceOver, which reads degree symbols poorly.
        var spoken: String?

        var spokenCoordinate: String { spoken ?? coordinate }
    }

    /// The simulated location; nil while nothing is simulated.
    var active: Place?
    var since: Date?
    /// After this the app may have ended without saying so; the widget then asks to check.
    var freshUntil: Date?
    /// The most used favorites, which the widget lists unless the person chose others.
    var favorites: [Place]
    /// All favorites in the app's order, to choose from in the widget's settings.
    var catalog: [Place]?

    static let empty = WidgetSnapshot(active: nil, since: nil, favorites: [])
    static let group = "group.com.rockykln.locsim"
    static let kind = "LocSimStatus"
    /// The Control Center switch, which shows whether a location is simulated.
    static let toggleKind = "com.rockykln.locsim.control.toggle"
    private static let key = "widgetSnapshot"

    /// The app has written a snapshot and it can be read now.
    static var isReadable: Bool {
        UserDefaults(suiteName: group)?.data(forKey: key) != nil
    }

    static func load() -> WidgetSnapshot {
        guard let data = UserDefaults(suiteName: group)?.data(forKey: key),
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) else { return .empty }
        return snapshot
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults(suiteName: Self.group)?.set(data, forKey: Self.key)
    }

    /// Opens LocSim and sets that favorite.
    static func url(forFavorite id: UUID) -> URL {
        URL(string: "locsim://favorite/\(id.uuidString)")!
    }
}
