import CoreLocation
import Foundation
import LocSimCore

/// Apple Maps offsets positions in mainland China (GCJ-02) while the iPhone is in China; the location
/// service takes GPS positions (WGS-84). GPS everywhere, map positions only at the map: every position
/// LocSim keeps or passes on is a GPS position (the pin, the simulated place, routes, favorites, recent
/// places, the last location, GPX files, widgets, the Live Activity, Shortcuts and iCloud). Only the
/// map works in map positions: what it draws is converted on the way in (`map(fromGPS:)`), and what it
/// gives, a long press, its center, search results and routes from Apple Maps, is converted once on
/// the way out (`gps(fromMap:)`). Typed, pasted and shown coordinates follow the setting Coordinates
/// in China instead (`gps(fromEntered:)`, `entered(fromGPS:)`), whatever the map does.
/// Whether the map is offset is learned by `MapOffsetProbe`; until it knows, nothing is converted.
/// When it finds out, only what the map draws moves; no kept or simulated place changes. Stored places
/// from build 14 and earlier are converted once, see StoredPositions; until then nothing is converted.
enum MapOffset {
    private static let lock = NSLock()
    private static var cached: MapOffsetState?

    /// What the probe found, kept across launches.
    static var state: MapOffsetState {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let data = UserDefaults.standard.data(forKey: SettingsKey.mapOffsetState)
        let state = data.flatMap { try? JSONDecoder().decode(MapOffsetState.self, from: $0) } ?? MapOffsetState()
        cached = state
        return state
    }

    static func save(_ state: MapOffsetState) {
        lock.lock()
        defer { lock.unlock() }
        cached = state
        UserDefaults.standard.set(try? JSONEncoder().encode(state), forKey: SettingsKey.mapOffsetState)
    }

    /// Set on the debug screen of test builds, to rule the probe out.
    enum Override: String, CaseIterable {
        case automatic, offset, notOffset
    }

    /// Only in test builds: a choice made there must not stay in force in the App Store build,
    /// which has no debug screen to undo it.
    static var override: Override {
        guard ProcessStats.isTestBuild else { return .automatic }
        return Override(rawValue: UserDefaults.standard.string(forKey: SettingsKey.mapOffsetOverride) ?? "") ?? .automatic
    }

    /// What the probe found, or what the debug screen chose.
    static var mode: MapOffsetState.Mode {
        switch override {
        case .offset: return .offset
        case .notOffset: return .notOffset
        case .automatic: return state.mode
        }
    }

    /// Whether map positions in mainland China are offset on this iPhone and LocSim converts them: only
    /// once the stored places hold GPS positions, see StoredPositions.
    static var isActive: Bool {
        mode == .offset && StoredPositions.areGPS
    }

    /// Where the map draws a GPS position.
    static func map(fromGPS c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        isActive ? ChinaOffset.map(fromGPS: c.geo).coordinate : c
    }

    /// The GPS position of a position the map gave, e.g. where it was pressed.
    static func gps(fromMap c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        isActive ? ChinaOffset.gps(fromMap: c.geo).coordinate : c
    }

    /// The GPS position of a place MapKit found, with the country MapKit gave for it, if any.
    static func gps(fromMap c: CLLocationCoordinate2D, country: String?) -> CLLocationCoordinate2D {
        isActive ? ChinaOffset.gps(fromMap: c.geo, country: country).coordinate : c
    }

    /// Typed or pasted coordinates, in the system chosen in Settings, as a GPS position.
    static func gps(fromEntered c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        switch EnteredCoordinates.current {
        case .gps: return c
        case .chineseMaps: return ChinaOffset.gps(fromMap: c.geo).coordinate
        }
    }

    /// A GPS position as LocSim shows and copies it: in the system chosen in Settings.
    static func entered(fromGPS c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        switch EnteredCoordinates.current {
        case .gps: return c
        case .chineseMaps: return ChinaOffset.map(fromGPS: c.geo).coordinate
        }
    }

    /// For Debug Info: no coordinates, only what was found.
    @MainActor
    static var debugLine: String {
        let state = state
        var line = "map offset: \(state.mode.rawValue)"
        if let confirmed = state.confirmed {
            line += ", confirmed \(Int(Date().timeIntervalSince(confirmed) / 60)) min ago"
        }
        if override != .automatic { line += ", override \(override.rawValue)" }
        // Until they are GPS positions, nothing is converted; see StoredPositions.
        line += StoredPositions.areGPS ? ", stored places gps" : ", stored places map"
        if let last = MapOffsetProbe.shared.lastComparison {
            line += String(format: "; last %@: %.0f m to fix, %.0f m to offset, %d s ago", last.result.rawValue,
                           last.toFix, last.toOffset, Int(Date().timeIntervalSince(last.at)))
        }
        line += "; entered \(EnteredCoordinates.current.rawValue)"
        return line
    }
}

/// Which system typed and pasted coordinates are in. Chinese map apps show GCJ-02; GPS devices and
/// most other apps WGS-84. Only positions in mainland China differ.
enum EnteredCoordinates: String, CaseIterable, Identifiable {
    case gps, chineseMaps

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gps: return String(localized: "GPS (WGS-84)")
        case .chineseMaps: return String(localized: "Chinese Maps (GCJ-02)")
        }
    }

    static var current: EnteredCoordinates {
        EnteredCoordinates(rawValue: UserDefaults.standard.string(forKey: SettingsKey.enteredCoordinates) ?? "") ?? .gps
    }
}

extension CLLocationCoordinate2D {
    var geo: GeoPoint { GeoPoint(self) }
}
