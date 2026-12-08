import Foundation
import LocSimCore

/// Up to build 14, favorites, recent places and the last location were stored as map positions (see
/// MapOffset). At the first launch of a later build they are converted to GPS positions once, before
/// anything reads, syncs or sends them. They differ only where the map was offset; elsewhere they are
/// GPS positions already and stay as they were.
enum StoredPositions {
    private static let lock = NSLock()
    private static var checked = false

    /// Cheap after the first call; safe from any thread.
    static func migrateOnce() {
        lock.lock()
        defer { lock.unlock() }
        guard !checked else { return }
        checked = true
        let defaults = UserDefaults.standard
        guard !Demo.isOn, !defaults.bool(forKey: SettingsKey.storedPositionsGPS) else { return }
        if MapOffset.isActive { convert(defaults) }
        defaults.set(true, forKey: SettingsKey.storedPositionsGPS)
    }

    private static func convert(_ defaults: UserDefaults) {
        // Kept for good: if anything went wrong, the favorites as they were can be restored from it.
        if let original = defaults.data(forKey: SettingsKey.favorites),
           defaults.object(forKey: SettingsKey.favoritesBeforeGPS) == nil {
            defaults.set(original, forKey: SettingsKey.favoritesBeforeGPS)
        }
        // The same conversion as for favorites that arrive from iCloud without the GPS mark, so both
        // sides of a sync still match; see FavoriteSync.
        let lists = [SettingsKey.favorites, SettingsKey.favoritesRemovedByICloud, SettingsKey.iCloudFavoritesDeleted,
                     SettingsKey.recents]
        for key in lists {
            // Only coordinates change: entries that cannot be read and all other fields stay.
            guard let data = defaults.data(forKey: key),
                  let converted = MapPositions.converted(data, { ChinaOffset.gps(fromMap: $0) }) else { continue }
            defaults.set(converted, forKey: key)
        }
        if let pair = defaults.array(forKey: SettingsKey.last) as? [Double], pair.count == 2 {
            let gps = ChinaOffset.gps(fromMap: GeoPoint(latitude: pair[0], longitude: pair[1]))
            if gps.latitude != pair[0] || gps.longitude != pair[1] {
                defaults.set([gps.latitude, gps.longitude], forKey: SettingsKey.last)
            }
        }
    }
}
