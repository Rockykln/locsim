import Foundation
import LocSimCore

/// Up to build 14, favorites, recent places and the last location were stored as map positions (see
/// MapOffset). A later build converts them to GPS positions once, before anything reads, syncs or sends
/// them. They differ only where the map was offset; elsewhere they are GPS positions already.
///
/// The conversion needs to know whether the map is offset. While the probe has not found out and places
/// near China are stored, it waits for a launch after it has; until then LocSim converts nothing at
/// all, as up to build 14, so nothing is stored in two systems at once. Without such places nothing
/// needs converting, but places near China may still arrive, e.g. from iCloud, before the probe finds
/// out; so this is settled only when it does, see `modeFound()`.
enum StoredPositions {
    private static let lock = NSLock()
    private static var checked = false
    private static var done = false
    /// Done for this launch without knowing whether the map is offset.
    private static var provisional = false

    /// The stored lists that hold positions. Each keeps its content from before the conversion under
    /// `backupKey(_:)`, for good.
    private static let lists = [SettingsKey.favorites, SettingsKey.favoritesRemovedByICloud,
                                SettingsKey.iCloudFavoritesDeleted, SettingsKey.recents]

    static func backupKey(_ key: String) -> String { key + "BeforeGPS" }

    /// Whether the stored places hold GPS positions; MapOffset converts only then.
    static var areGPS: Bool {
        migrateOnce()
        lock.lock()
        defer { lock.unlock() }
        return done
    }

    /// Cheap after the first call; safe from any thread.
    static func migrateOnce() {
        lock.lock()
        defer { lock.unlock() }
        guard !checked else { return }
        checked = true
        let defaults = UserDefaults.standard
        // Demo places are not stored.
        if Demo.isOn || defaults.bool(forKey: SettingsKey.storedPositionsGPS) {
            done = true
            return
        }
        switch MapOffset.mode {
        case .offset: convert(defaults)
        case .notOffset: break
        case .unknown:
            if storesPlacesNearChina(defaults) { return }
            provisional = true
            done = true
            return
        }
        defaults.set(true, forKey: SettingsKey.storedPositionsGPS)
        done = true
    }

    /// The probe found out whether the map is offset, or the debug screen chose. Until then, nothing was
    /// converted at this launch; places near China that arrived meanwhile are map positions of an
    /// offset map, so they wait for the next launch, as if they had been stored before.
    static func modeFound() {
        migrateOnce()
        lock.lock()
        defer { lock.unlock() }
        guard provisional, MapOffset.mode != .unknown else { return }
        provisional = false
        let defaults = UserDefaults.standard
        if MapOffset.mode == .offset, storesPlacesNearChina(defaults) {
            done = false
            return
        }
        defaults.set(true, forKey: SettingsKey.storedPositionsGPS)
    }

    private static func storesPlacesNearChina(_ defaults: UserDefaults) -> Bool {
        var points = lists.compactMap { defaults.data(forKey: $0) }.flatMap { MapPositions.points(in: $0) }
        if let pair = defaults.array(forKey: SettingsKey.last) as? [Double], pair.count == 2 {
            points.append(GeoPoint(latitude: pair[0], longitude: pair[1]))
        }
        return points.contains { ChinaOffset.mayBeInMainland($0) }
    }

    /// Always from the content before the conversion: one cut short at an earlier launch is done again
    /// from the start, never applied twice.
    private static func convert(_ defaults: UserDefaults) {
        for key in lists {
            guard let data = defaults.data(forKey: backupKey(key)) ?? defaults.data(forKey: key) else { continue }
            if defaults.object(forKey: backupKey(key)) == nil { defaults.set(data, forKey: backupKey(key)) }
            // Only coordinates change: entries that cannot be read and all other fields stay.
            if let converted = MapPositions.converted(data, { ChinaOffset.gps(fromMap: $0) }) {
                defaults.set(converted, forKey: key)
            }
        }
        let lastBackup = backupKey(SettingsKey.last)
        if let pair = (defaults.array(forKey: lastBackup) ?? defaults.array(forKey: SettingsKey.last)) as? [Double],
           pair.count == 2 {
            if defaults.object(forKey: lastBackup) == nil { defaults.set(pair, forKey: lastBackup) }
            let gps = ChinaOffset.gps(fromMap: GeoPoint(latitude: pair[0], longitude: pair[1]))
            defaults.set([gps.latitude, gps.longitude], forKey: SettingsKey.last)
        }
    }
}
