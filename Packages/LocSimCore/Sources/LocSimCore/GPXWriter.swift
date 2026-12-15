import Foundation

/// GPX 1.1 as Xcode and map apps read it: one waypoint per place, or one track.
public enum GPXWriter {
    public struct Place: Equatable, Sendable {
        public var name: String
        public var latitude: Double
        public var longitude: Double

        public init(name: String, latitude: Double, longitude: Double) {
            self.name = name
            self.latitude = latitude
            self.longitude = longitude
        }
    }

    public static func document(title: String, places: [Place]) -> String {
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="LocSim" xmlns="http://www.topografix.com/GPX/1/1">"#,
        ]
        let heading = text(title)
        if !heading.isEmpty {
            lines += ["  <metadata>", "    <name>\(heading)</name>", "  </metadata>"]
        }
        for place in places where isValid(place) {
            lines.append(#"  <wpt lat="\#(number(place.latitude))" lon="\#(longitude(place.longitude))">"#)
            let name = text(place.name)
            if !name.isEmpty { lines.append("    <name>\(name)</name>") }
            lines.append("  </wpt>")
        }
        lines.append("</gpx>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// One track with a time stamp on every point, so the speeds come back when the file is
    /// opened again, in LocSim or in Xcode. `times` are seconds from `start`, one per point.
    public static func track(title: String, points: [GeoPoint], times: [Double], start: Date) -> String {
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="LocSim" xmlns="http://www.topografix.com/GPX/1/1">"#,
        ]
        let heading = text(title)
        if !heading.isEmpty {
            lines += ["  <metadata>", "    <name>\(heading)</name>", "  </metadata>"]
        }
        lines.append("  <trk>")
        if !heading.isEmpty { lines.append("    <name>\(heading)</name>") }
        lines.append("    <trkseg>")
        for (i, point) in points.enumerated() {
            let place = Place(name: "", latitude: point.latitude, longitude: point.longitude)
            guard isValid(place) else { continue }
            lines.append(#"      <trkpt lat="\#(number(point.latitude))" lon="\#(longitude(point.longitude))">"#)
            if i < times.count, times[i].isFinite {
                lines.append("        <time>\(timeStamp(start.addingTimeInterval(times[i])))</time>")
            }
            lines.append("      </trkpt>")
        }
        lines += ["    </trkseg>", "  </trk>", "</gpx>"]
        return lines.joined(separator: "\n") + "\n"
    }

    /// UTC with milliseconds: whole seconds would merge close points at high speed.
    static func timeStamp(_ date: Date) -> String { stampFormatter.string(from: date) }

    private static let stampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    /// Always a dot and 7 decimals (about 1 cm), whatever the display setting or the locale.
    static func number(_ value: Double) -> String {
        let formatted = String(format: "%.7f", value)
        // -0.0000000 for tiny negative values
        return formatted.hasPrefix("-") && formatted.dropFirst().allSatisfy({ $0 == "0" || $0 == "." })
            ? String(formatted.dropFirst()) : formatted
    }

    /// The schema allows -180 but not 180, which is the same meridian.
    static func longitude(_ value: Double) -> String {
        let formatted = number(value)
        return formatted == "180.0000000" ? "-180.0000000" : formatted
    }

    static func isValid(_ place: Place) -> Bool {
        place.latitude.isFinite && place.longitude.isFinite
            && abs(place.latitude) <= 90 && abs(place.longitude) <= 180
    }

    /// Escapes markup and drops characters XML 1.0 does not allow; line breaks and tabs become spaces.
    static func text(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&": out.append(contentsOf: "&amp;".unicodeScalars)
            case "<": out.append(contentsOf: "&lt;".unicodeScalars)
            case ">": out.append(contentsOf: "&gt;".unicodeScalars)
            case "\"": out.append(contentsOf: "&quot;".unicodeScalars)
            case "'": out.append(contentsOf: "&apos;".unicodeScalars)
            case "\t", "\n", "\r": out.append(" ")
            default:
                switch scalar.value {
                case 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: out.append(scalar)
                default: break
                }
            }
        }
        return String(out).trimmingCharacters(in: .whitespaces)
    }
}

public enum ExportFileName {
    /// A name every file system takes: no path separators or reserved characters, no leading
    /// or trailing dot, at most 80 characters.
    public static func make(_ name: String, fallback: String) -> String {
        let reserved = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.value {
            // Bidi embeddings, overrides and isolates could make the name show another extension.
            case 0x202A...0x202E, 0x2066...0x2069:
                scalars.append(" ")
            // Joiners and tag characters belong to emoji sequences and words.
            case 0x200C, 0x200D, 0xE0020...0xE007F:
                scalars.append(scalar)
            default:
                if reserved.contains(scalar) || scalar.properties.generalCategory == .control {
                    scalars.append(" ")
                } else if scalar.properties.generalCategory != .format {
                    scalars.append(scalar)
                }
            }
        }
        var cleaned = String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        cleaned = String(cleaned.prefix(80))
        // File names may have 255 bytes; one emoji can take 25, and ".gpx" follows.
        while cleaned.utf8.count > 200 { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        return cleaned.isEmpty ? fallback : cleaned
    }
}
