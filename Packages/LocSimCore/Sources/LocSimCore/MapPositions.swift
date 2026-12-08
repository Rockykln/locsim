import Foundation

/// Up to build 14, LocSim kept positions as the map showed them: in mainland China, where the map may
/// be offset, its stored lists and the favorites it sent through iCloud hold map positions. Later
/// builds keep GPS positions and convert those lists once.
public enum MapPositions {
    /// A stored list, a JSON array of objects with `latitude` and `longitude` such as the favorites or
    /// the recent places, with each position passed through `convert`. Every other field stays as it
    /// is, and so do entries that cannot be read. nil when nothing changed or the data is no such list.
    public static func converted(_ data: Data, _ convert: (GeoPoint) -> GeoPoint) -> Data? {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        var changed = false
        let result = list.map { element -> Any in
            guard var entry = element as? [String: Any], let lat = number(entry["latitude"]),
                  let lon = number(entry["longitude"]) else { return element }
            let p = convert(GeoPoint(latitude: lat, longitude: lon))
            guard p.latitude != lat || p.longitude != lon else { return element }
            entry["latitude"] = p.latitude
            entry["longitude"] = p.longitude
            changed = true
            return entry
        }
        guard changed, JSONSerialization.isValidJSONObject(result) else { return nil }
        return try? JSONSerialization.data(withJSONObject: result)
    }

    /// Whether a favorites list from iCloud holds map positions. Lists from earlier builds carry no flag;
    /// they are read as the map positions of a device like this one, which differ from GPS positions
    /// only while its map is offset.
    public static func needsConversion(gpsFlag: Bool?, mapOffset: Bool) -> Bool {
        gpsFlag != true && mapOffset
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let value as Double: return value
        case let value as Int: return Double(value)
        case let value as NSNumber: return value.doubleValue
        default: return nil
        }
    }
}
