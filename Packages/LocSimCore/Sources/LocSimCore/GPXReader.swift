import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Places, routes and tracks of a GPX file (1.0 or 1.1), as Xcode, map apps and sports apps write
/// them. Files come from anywhere, so size and point count are limited and external entities
/// are never loaded.
public enum GPXReader {
    public struct Point: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        public var time: Date?

        public init(latitude: Double, longitude: Double, time: Date? = nil) {
            self.latitude = latitude
            self.longitude = longitude
            self.time = time
        }
    }

    public struct Waypoint: Equatable, Sendable {
        public var name: String?
        public var latitude: Double
        public var longitude: Double

        public init(name: String?, latitude: Double, longitude: Double) {
            self.name = name
            self.latitude = latitude
            self.longitude = longitude
        }
    }

    /// A track (trk) with its segments, or a route (rte) as one segment.
    public struct Track: Equatable, Sendable {
        public var name: String?
        public var segments: [[Point]]

        public init(name: String?, segments: [[Point]]) {
            self.name = name
            self.segments = segments
        }

        public var points: [Point] { segments.flatMap { $0 } }
    }

    public struct Document: Equatable, Sendable {
        public var name: String?
        public var waypoints: [Waypoint]
        public var tracks: [Track]
    }

    public enum Failure: Error, Equatable {
        case tooLarge
        case tooManyPoints
        case notGPX
        case unreadable
    }

    public static let maxBytes = 10_000_000
    public static let maxPoints = 50_000

    public static func read(_ data: Data) throws -> Document {
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        let reader = Parser()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        let ok = parser.parse()
        if let failure = reader.failure { throw failure }
        guard ok else { throw Failure.unreadable }
        guard reader.sawRoot else { throw Failure.notGPX }
        return Document(name: reader.documentName, waypoints: reader.waypoints, tracks: reader.tracks)
    }

    /// Time stamps as GPX writes them: ISO 8601 with or without fractions of a second. Without a
    /// time zone they are UTC, as GPX specifies.
    static func date(_ text: String) -> Date? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return quickDate(value) ?? formatterDate(value)
    }

    static func formatterDate(_ value: String) -> Date? {
        // Fractions first: a lenient formatter could read "10:00:00.5" as "10:00:00".
        fractional.date(from: value) ?? plain.date(from: value)
            ?? fractionalUTC.date(from: value) ?? plainUTC.date(from: value)
    }

    /// The usual form, YYYY-MM-DDTHH:MM:SS with optional fractions and Z or ±HH:MM, read by hand:
    /// the formatters take about 50 µs a try, which made a track with 49,000 points take seconds
    /// to open. Anything else is left to the formatters.
    static func quickDate(_ value: String) -> Date? {
        let b = Array(value.utf8)
        guard b.count >= 19 else { return nil }
        func number(_ from: Int, _ count: Int) -> Int? {
            var n = 0
            for i in from..<from + count {
                guard b[i] >= 48, b[i] <= 57 else { return nil }
                n = n * 10 + Int(b[i] - 48)
            }
            return n
        }
        guard b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-"), b[10] == UInt8(ascii: "T"),
              b[13] == UInt8(ascii: ":"), b[16] == UInt8(ascii: ":"),
              let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
              let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
              (1...12).contains(month), hour < 24, minute < 60, second < 60
        else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day >= 1, day <= lengths[month - 1] else { return nil }

        var i = 19
        var fraction = 0.0
        if i < b.count, b[i] == UInt8(ascii: ".") {
            i += 1
            let start = i
            var scale = 0.1
            while i < b.count, b[i] >= 48, b[i] <= 57 {
                fraction += Double(b[i] - 48) * scale
                scale /= 10
                i += 1
            }
            guard i > start else { return nil }
        }
        // Without a zone: UTC, as GPX specifies.
        var offset = 0
        if i < b.count {
            let sign = b[i]
            if sign == UInt8(ascii: "Z"), i + 1 == b.count {
                offset = 0
            } else if sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-"), i + 6 == b.count,
                      b[i + 3] == UInt8(ascii: ":"), let h = number(i + 1, 2), let m = number(i + 4, 2),
                      h < 24, m < 60 {
                offset = (h * 3_600 + m * 60) * (sign == UInt8(ascii: "-") ? -1 : 1)
            } else {
                return nil
            }
        }
        // Days since 1970-01-01 in the Gregorian calendar (days_from_civil by Howard Hinnant).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }

    private static let plainUTC: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    private static let fractionalUTC: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [
            .withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime, .withFractionalSeconds,
        ]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    private static let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private final class Parser: NSObject, XMLParserDelegate {
        var sawRoot = false
        var failure: Failure?
        var documentName: String?
        var waypoints: [Waypoint] = []
        var tracks: [Track] = []

        private var path: [String] = []
        private var text = ""
        private var count = 0
        private var point: Point?
        private var pointName: String?
        private var trackName: String?
        private var segments: [[Point]] = []
        private var segment: [Point] = []

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            let element = local(name)
            if path.isEmpty {
                guard element == "gpx" else {
                    failure = .notGPX
                    parser.abortParsing()
                    return
                }
                sawRoot = true
            }
            // Anything vendors put in extensions is left alone.
            if path.contains("extensions") {
                path.append(element)
                return
            }
            path.append(element)
            text = ""
            switch element {
            case "wpt", "trkpt", "rtept":
                count += 1
                guard count <= GPXReader.maxPoints else {
                    failure = .tooManyPoints
                    parser.abortParsing()
                    return
                }
                point = coordinate(attributes)
                pointName = nil
            case "trk", "rte":
                trackName = nil
                segments = []
                segment = []
            case "trkseg":
                segment = []
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        // Some apps write names as <name><![CDATA[Home]]></name>.
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            text += String(decoding: CDATABlock, as: UTF8.self)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let element = local(name)
            defer { path.removeLast() }
            guard !path.dropLast().contains("extensions") else { return }
            let parent = path.count >= 2 ? path[path.count - 2] : ""
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch element {
            case "name":
                guard !value.isEmpty else { break }
                switch parent {
                case "wpt", "trkpt", "rtept": pointName = value
                case "trk", "rte": trackName = value
                case "metadata", "gpx": documentName = documentName ?? value
                default: break
                }
            case "time":
                if ["wpt", "trkpt", "rtept"].contains(parent) { point?.time = GPXReader.date(value) }
            case "wpt":
                if let point {
                    waypoints.append(Waypoint(name: pointName, latitude: point.latitude, longitude: point.longitude))
                }
                point = nil
            case "trkpt", "rtept":
                if let point { segment.append(point) }
                point = nil
            case "trkseg":
                if !segment.isEmpty { segments.append(segment) }
                segment = []
            case "trk", "rte":
                if element == "rte", !segment.isEmpty { segments.append(segment) }
                if !segments.isEmpty { tracks.append(Track(name: trackName, segments: segments)) }
                segments = []
                segment = []
            default:
                break
            }
            text = ""
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failure = failure ?? .unreadable
        }

        /// Without its namespace prefix, e.g. "gpx:trkpt".
        private func local(_ name: String) -> String {
            name.split(separator: ":").last.map(String.init) ?? name
        }

        private func coordinate(_ attributes: [String: String]) -> Point? {
            guard let lat = attributes["lat"].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
                  let lon = attributes["lon"].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
                  lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180 else { return nil }
            return Point(latitude: lat, longitude: lon)
        }
    }
}

/// A GPX track as a route: its path and, from its time stamps, the speeds it was recorded at.
public struct TrackPlan: Equatable, Sendable {
    public let path: RoutePath
    /// Recorded speeds by distance, before any factor or limit; empty without usable time stamps.
    private let pieces: [SpeedProfile.Piece]

    /// Slower than this is GPS noise while standing, not a speed to play.
    static let minimumSpeed = 0.3

    /// nil when the track has fewer than two distinct points.
    public init?(_ track: GPXReader.Track) {
        // A stop shows as the same place several times: arriving at its first time, leaving at its last.
        var stops: [Stop] = []
        for point in track.points {
            if let last = stops.last, RouteMath.distance(last.place, Self.geo(point)) <= 0.01 {
                if let time = point.time {
                    stops[stops.count - 1].left = time
                    if stops[stops.count - 1].arrived == nil { stops[stops.count - 1].arrived = time }
                }
                continue
            }
            stops.append(Stop(place: Self.geo(point), arrived: point.time, left: point.time))
        }
        let path = RoutePath(stops.map(\.place))
        guard path.points.count >= 2, path.points.count == stops.count else { return nil }
        self.path = path
        self.pieces = Self.pieces(stops, offsets: path.offsets)
    }

    public var length: Double { path.length }
    public var hasTimes: Bool { !pieces.isEmpty }

    /// The recorded speeds, `factor` times faster, at most 200 km/h; nil without usable time stamps.
    public func recorded(factor: Double = 1) -> SpeedProfile? {
        guard !pieces.isEmpty else { return nil }
        let fastest = RouteSpeed.metersPerSecond(RouteSpeed.range(.kilometersPerHour).upperBound, .kilometersPerHour)
        let factor = max(factor, 0.1)
        return SpeedProfile(pieces.map { .init(start: $0.start, speed: min($0.speed * factor, fastest)) })
    }

    /// Seconds of movement at the recorded speeds; nil without them.
    public func recordedDuration(factor: Double = 1) -> Double? {
        recorded(factor: factor).map { $0.time(from: 0, to: length) }
    }

    private struct Stop {
        var place: GeoPoint
        var arrived: Date?
        var left: Date?
    }

    /// Speeds between points with time stamps; time spent standing is left out, a route moves all
    /// the time. Points with the same time as the one before (several a second, stamped in whole
    /// seconds), an earlier time or none share the speed from the last point whose time moved on to
    /// the next later one. Without times for most of the way there are no speeds.
    private static func pieces(_ points: [Stop], offsets: [Double]) -> [SpeedProfile.Piece] {
        var pieces: [SpeedProfile.Piece] = []
        var measured = 0.0
        var anchor: (index: Int, time: Date)?
        for i in points.indices {
            guard let arrived = points[i].arrived, let left = points[i].left else { continue }
            guard let from = anchor else {
                anchor = (i, left)
                continue
            }
            if arrived > from.time {
                let meters = offsets[i] - offsets[from.index]
                let speed = meters / arrived.timeIntervalSince(from.time)
                if meters > 0, speed >= minimumSpeed {
                    pieces.append(.init(start: offsets[from.index], speed: speed))
                    measured += meters
                }
                anchor = (i, left)
            } else if left > from.time {
                // Stood here after arriving within the same second: the standing is left out.
                anchor = (i, left)
            }
        }
        // A few stamps in a long track say little about its speed.
        guard measured >= 0.5 * (offsets.last ?? 0) else { return [] }
        return pieces
    }

    private static func geo(_ point: GPXReader.Point) -> GeoPoint {
        GeoPoint(latitude: point.latitude, longitude: point.longitude)
    }
}
