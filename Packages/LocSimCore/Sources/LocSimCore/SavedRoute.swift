import Foundation

/// A route kept to play again exactly as it was: its path, how it moved and at what speed.
/// The path is stored, not start and destination, so it plays the same way later, also offline
/// and without asking Apple Maps again.
public struct SavedRoute: Codable, Equatable, Identifiable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case straight, driving, walking, track
    }

    public static let maxPoints = GPXReader.maxPoints

    public var id: UUID
    public var name: String
    public var created: Date
    /// When the name last changed; with iCloud the newer change wins.
    public var modified: Date
    public var mode: Mode
    /// Names of the places it started and ended at, if they had one.
    public var origin: String?
    public var destination: String?
    public private(set) var points: [GeoPoint]
    /// Speeds by road (by car) or as recorded (track), by meters along `points`; for a track
    /// already `factor` times faster, as the route bar plays them.
    public private(set) var automatic: [SpeedProfile.Piece]?
    /// The speed chosen when it was saved, in meters per second; nil for the automatic speeds.
    public var speed: Double?
    /// For a track: how many times faster than recorded `automatic` is.
    public var factor: Int
    /// Meters, measured once when saved, so a list needs no path.
    public private(set) var length: Double

    /// nil for a path with fewer than two points. Long paths keep only the points needed to
    /// follow them within a meter, and at most `maxPoints`.
    public init?(
        id: UUID = UUID(), name: String, created: Date = Date(), mode: Mode, origin: String?, destination: String?,
        path: RoutePath, automatic: SpeedProfile?, speed: Double?, factor: Int = 1, maxPoints: Int = Self.maxPoints
    ) {
        var tolerance = 1.0
        var points = path.simplified(tolerance: tolerance)
        while points.count > maxPoints {
            tolerance *= 2
            points = path.simplified(tolerance: tolerance)
        }
        let kept = RoutePath(points)
        guard kept.points.count >= 2 else { return nil }
        self.id = id
        self.name = name
        self.created = created
        self.modified = created
        self.mode = mode
        self.origin = origin
        self.destination = destination
        self.points = kept.points
        // Leaving out points makes the path a little shorter; the speeds move along with it.
        let scale = path.length > 0 ? kept.length / path.length : 1
        self.automatic = automatic.map { profile in
            profile.pieces.map { SpeedProfile.Piece(start: $0.start * scale, speed: $0.speed) }
        }
        self.speed = speed
        self.factor = max(1, factor)
        self.length = kept.length
    }

    public var path: RoutePath { RoutePath(points) }

    public var automaticProfile: SpeedProfile? { automatic.map(SpeedProfile.init) }

    /// What plays: the chosen speed, or the automatic speeds.
    public var profile: SpeedProfile {
        if let speed { return .constant(speed) }
        // Saved without either only by a damaged file: walking pace then.
        return automaticProfile ?? .constant(RouteSpeed.metersPerSecond(5, .kilometersPerHour))
    }

    /// Seconds it takes at `profile`.
    public var duration: Double { profile.time(from: 0, to: length) }

    /// A GPX file with the path as a track, time-stamped at `profile` from `created` on, so
    /// the speeds come back when it is opened again. `convert` turns a stored point into the
    /// one the file holds.
    public func gpx(convert: (GeoPoint) -> GeoPoint = { $0 }) -> String {
        let path = self.path
        let profile = self.profile
        var times: [Double] = []
        times.reserveCapacity(path.offsets.count)
        var elapsed = 0.0
        for i in path.offsets.indices {
            if i > 0 { elapsed += profile.time(from: path.offsets[i - 1], to: path.offsets[i]) }
            times.append(elapsed)
        }
        return GPXWriter.track(title: name, points: path.points.map(convert), times: times, start: created)
    }

    // Stored compactly: points and speeds as flat lists of numbers, rounded to what matters
    // (coordinates to about 1 cm, meters to 1 cm, speeds to 1 cm/s). The length is measured again.

    private enum CodingKeys: String, CodingKey {
        case format, id, name, created, modified, mode, origin, destination, points, automatic, speed, factor
    }

    /// Raise it for any change an older version would misread, such as a new mode or another way
    /// to store the points: older versions then keep such a file aside and never write it.
    /// A field they can do without needs no new format: files are copied and renamed as they
    /// are, so an older version keeps fields it does not know.
    public static let format = 1

    /// Stored by a later version in a way this one cannot read.
    public struct NewerFormat: Error, Equatable {
        public let format: Int
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let format = (try? c.decode(Int.self, forKey: .format)) ?? 1
        guard format <= Self.format else { throw NewerFormat(format: format) }
        // Fields added later get defaults, so older and newer files both still load.
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        created = (try? c.decode(Date.self, forKey: .created)) ?? Date(timeIntervalSince1970: 0)
        modified = (try? c.decode(Date.self, forKey: .modified)) ?? created
        mode = (try? c.decode(Mode.self, forKey: .mode)) ?? .straight
        origin = try? c.decode(String.self, forKey: .origin)
        destination = try? c.decode(String.self, forKey: .destination)
        let flat = try c.decode([Double].self, forKey: .points)
        var points: [GeoPoint] = []
        points.reserveCapacity(flat.count / 2)
        var i = 0
        while i + 1 < flat.count {
            points.append(GeoPoint(latitude: flat[i], longitude: flat[i + 1]))
            i += 2
        }
        let path = RoutePath(points)
        guard path.points.count >= 2 else {
            throw DecodingError.dataCorruptedError(forKey: .points, in: c, debugDescription: "fewer than two points")
        }
        self.points = path.points
        if let pieces = try? c.decode([Double].self, forKey: .automatic), pieces.count >= 2 {
            var result: [SpeedProfile.Piece] = []
            var j = 0
            while j + 1 < pieces.count {
                result.append(.init(start: pieces[j], speed: pieces[j + 1]))
                j += 2
            }
            automatic = result
        } else {
            automatic = nil
        }
        speed = (try? c.decode(Double.self, forKey: .speed)).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        factor = max(1, (try? c.decode(Int.self, forKey: .factor)) ?? 1)
        length = path.length
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.format, forKey: .format)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(created, forKey: .created)
        try c.encode(modified, forKey: .modified)
        try c.encode(mode, forKey: .mode)
        try c.encodeIfPresent(origin, forKey: .origin)
        try c.encodeIfPresent(destination, forKey: .destination)
        try c.encode(points.flatMap { [Self.round($0.latitude, 7), Self.round($0.longitude, 7)] }, forKey: .points)
        if let automatic {
            try c.encode(automatic.flatMap { [Self.round($0.start, 2), Self.round($0.speed, 2)] }, forKey: .automatic)
        }
        try c.encodeIfPresent(speed.map { Self.round($0, 3) }, forKey: .speed)
        try c.encode(factor, forKey: .factor)
    }

    /// A stored route with a new name, changed in place so that fields from a later version stay.
    /// Throws when the result would not load, e.g. for a file of a newer format.
    public static func renamed(_ data: Data, to name: String, at date: Date) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "not a route"))
        }
        // JSONEncoder's default for dates, as the rest of the file uses.
        object[CodingKeys.name.rawValue] = name
        object[CodingKeys.modified.rawValue] = date.timeIntervalSinceReferenceDate
        let result = try JSONSerialization.data(withJSONObject: object)
        _ = try JSONDecoder().decode(SavedRoute.self, from: result)
        return result
    }

    static func round(_ value: Double, _ decimals: Int) -> Double {
        let scale = pow(10, Double(decimals))
        return (value * scale).rounded() / scale
    }
}
