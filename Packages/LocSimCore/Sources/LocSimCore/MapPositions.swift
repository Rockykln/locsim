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

    /// Every position in a stored list as `converted(_:_:)` reads it; empty for data that is no such list.
    public static func points(in data: Data) -> [GeoPoint] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        return list.compactMap { element in
            guard let entry = element as? [String: Any], let lat = number(entry["latitude"]),
                  let lon = number(entry["longitude"]) else { return nil }
            return GeoPoint(latitude: lat, longitude: lon)
        }
    }

    /// A favorite's id and position.
    public struct Entry: Sendable {
        public var id: UUID
        public var point: GeoPoint

        public init(id: UUID, point: GeoPoint) {
            self.id = id
            self.point = point
        }
    }

    /// Two positions of the same favorite closer than this, in meters, are the same position.
    public static let samePlace = 1.0

    /// The positions of a favorites list from iCloud as GPS positions, on an iPhone that converted its
    /// own stored places. A list is marked when its sender kept GPS positions, but the mark alone cannot
    /// be trusted: an earlier build drops it when it passes on a list it received, and a device whose
    /// map is not offset marks this device's old map positions as they were. So each favorite is
    /// decided on its own:
    /// - where this device holds the same favorite now (`current`): a GPS position already, kept;
    /// - where this device held it before converting (`before`): a map position, converted;
    /// - anything else is new here and converted only when the list has no mark (`marked`).
    public static func fromICloud(
        _ entries: [Entry], marked: Bool, current: [Entry], before: [Entry], convert: (GeoPoint) -> GeoPoint
    ) -> [GeoPoint] {
        let now = Dictionary(grouping: current, by: { $0.id })
        let earlier = Dictionary(grouping: before, by: { $0.id })
        func held(_ entries: [Entry]?, at p: GeoPoint) -> Bool {
            entries?.contains { RouteMath.distance($0.point, p) < samePlace } ?? false
        }
        return entries.map { entry in
            if held(now[entry.id], at: entry.point) { return entry.point }
            if held(earlier[entry.id], at: entry.point) || !marked { return convert(entry.point) }
            return entry.point
        }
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
