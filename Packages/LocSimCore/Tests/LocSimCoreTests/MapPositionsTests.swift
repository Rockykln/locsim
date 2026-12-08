import Foundation
import XCTest
@testable import LocSimCore

final class MapPositionsTests: XCTestCase {
    /// As the app stores favorites.
    private struct Favorite: Codable, Equatable {
        var id: UUID
        var name: String
        var latitude: Double
        var longitude: Double
    }

    private let beijing = Favorite(id: UUID(), name: "Tiananmen", latitude: 39.90832, longitude: 116.57537)
    private let paris = Favorite(id: UUID(), name: "Paris", latitude: 48.8566, longitude: 2.3522)
    private let hongKong = Favorite(id: UUID(), name: "Central", latitude: 22.2800, longitude: 114.1588)

    // JSONSerialization gives NSNumber on Apple platforms, Swift numbers elsewhere.
    private func number(_ value: Any?) -> Double? {
        (value as? Double) ?? (value as? Int).map(Double.init) ?? (value as? NSNumber)?.doubleValue
    }

    private func objects(_ data: Data) throws -> [Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [Any])
    }

    func testConvertsOnlyMainlandPositions() throws {
        let data = try JSONEncoder().encode([beijing, paris, hongKong])
        let converted = try XCTUnwrap(MapPositions.converted(data, ChinaOffset.gps(fromMap:)))
        let list = try JSONDecoder().decode([Favorite].self, from: converted)
        XCTAssertEqual(list.map(\.id), [beijing.id, paris.id, hongKong.id])
        XCTAssertEqual(list.map(\.name), ["Tiananmen", "Paris", "Central"])
        let expected = ChinaOffset.gps(fromMap: GeoPoint(latitude: beijing.latitude, longitude: beijing.longitude))
        XCTAssertEqual(list[0].latitude, expected.latitude, accuracy: 1e-9)
        XCTAssertEqual(list[0].longitude, expected.longitude, accuracy: 1e-9)
        XCTAssertEqual(list[1], paris)
        XCTAssertEqual(list[2], hongKong)
    }

    func testKeepsWhatItCannotRead() throws {
        let text = """
            [{"id":"\(beijing.id.uuidString)","name":"Tiananmen","latitude":39.90832,"longitude":116.57537,"note":"kept"},
             "not an entry", {"name":"No longitude","latitude":39.9}, {"latitude":"39.9","longitude":"116.4"}, null, 7]
            """
        let converted = try XCTUnwrap(MapPositions.converted(Data(text.utf8), ChinaOffset.gps(fromMap:)))
        let list = try objects(converted)
        XCTAssertEqual(list.count, 6)
        let first = try XCTUnwrap(list[0] as? [String: Any])
        XCTAssertEqual(first["note"] as? String, "kept")
        XCTAssertEqual(first["name"] as? String, "Tiananmen")
        XCTAssertEqual(first["id"] as? String, beijing.id.uuidString)
        XCTAssertNotEqual(number(first["latitude"]), 39.90832)
        XCTAssertEqual(list[1] as? String, "not an entry")
        XCTAssertEqual((list[2] as? [String: Any])?["name"] as? String, "No longitude")
        XCTAssertEqual((list[3] as? [String: Any])?["latitude"] as? String, "39.9")
        XCTAssertTrue(list[4] is NSNull)
        XCTAssertEqual(number(list[5]), 7)
    }

    func testNothingToChange() throws {
        // Outside mainland China, or an empty list: the stored data stays untouched.
        XCTAssertNil(MapPositions.converted(try JSONEncoder().encode([paris, hongKong]), ChinaOffset.gps(fromMap:)))
        XCTAssertNil(MapPositions.converted(Data("[]".utf8), ChinaOffset.gps(fromMap:)))
        // Not a list: left for the app, which keeps unreadable data as it is.
        XCTAssertNil(MapPositions.converted(Data("{\"latitude\":39.9,\"longitude\":116.4}".utf8), ChinaOffset.gps(fromMap:)))
        XCTAssertNil(MapPositions.converted(Data("not json".utf8), ChinaOffset.gps(fromMap:)))
        XCTAssertNil(MapPositions.converted(Data(), ChinaOffset.gps(fromMap:)))
    }

    func testRecentPlacesWithoutName() throws {
        let text = #"[{"id":"\#(UUID().uuidString)","latitude":31.2304,"longitude":121.4737}]"#
        let converted = try XCTUnwrap(MapPositions.converted(Data(text.utf8), ChinaOffset.gps(fromMap:)))
        let entry = try XCTUnwrap(try objects(converted).first as? [String: Any])
        XCTAssertNil(entry["name"])
        XCTAssertEqual(entry.count, 3)
    }

    /// The stored list is converted once at launch, a list from iCloud each time it arrives: the same
    /// favorites must still match on both sides, by id and by place.
    func testStoredAndSyncedListsAgree() throws {
        let stored = try JSONDecoder().decode(
            [Favorite].self,
            from: try XCTUnwrap(MapPositions.converted(try JSONEncoder().encode([beijing, paris]), ChinaOffset.gps(fromMap:))))
        let synced = [beijing, paris].map { favorite -> Favorite in
            var favorite = favorite
            let gps = ChinaOffset.gps(fromMap: GeoPoint(latitude: favorite.latitude, longitude: favorite.longitude))
            favorite.latitude = gps.latitude
            favorite.longitude = gps.longitude
            return favorite
        }
        for (a, b) in zip(stored, synced) {
            XCTAssertEqual(a.id, b.id)
            XCTAssertLessThan(RouteMath.distance(GeoPoint(latitude: a.latitude, longitude: a.longitude),
                                                 GeoPoint(latitude: b.latitude, longitude: b.longitude)), 0.001)
        }
    }

    // MARK: - Favorites from iCloud, on an iPhone whose map is offset

    private let shanghai = Favorite(id: UUID(), name: "Bund", latitude: 31.2304, longitude: 121.4737)

    private func entry(_ f: Favorite) -> MapPositions.Entry {
        .init(id: f.id, point: GeoPoint(latitude: f.latitude, longitude: f.longitude))
    }

    private func toGPS(_ p: GeoPoint) -> GeoPoint { ChinaOffset.gps(fromMap: p) }

    /// As this device converted it at launch.
    private func converted(_ f: Favorite) -> Favorite {
        let p = toGPS(GeoPoint(latitude: f.latitude, longitude: f.longitude))
        var f = f
        f.latitude = p.latitude
        f.longitude = p.longitude
        return f
    }

    private func assertSame(_ a: [GeoPoint], _ b: [Favorite], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, file: file, line: line)
        for (p, f) in zip(a, b) {
            let d = RouteMath.distance(p, GeoPoint(latitude: f.latitude, longitude: f.longitude))
            XCTAssertLessThan(d, 0.001, "\(f.name) is \(d) m off", file: file, line: line)
        }
    }

    func testTheListAnEarlierBuildLeftInICloud() {
        // iCloud still holds the map positions this device converted at launch.
        let before = [beijing, paris, hongKong]
        let current = before.map(converted)
        XCTAssertGreaterThan(RouteMath.distance(entry(beijing).point, entry(current[0]).point), 100)
        let result = MapPositions.fromICloud(before.map(entry), marked: false, current: current.map(entry),
                                             before: before.map(entry), convert: toGPS)
        assertSame(result, current)
    }

    func testGPSPositionsPassedBackByAnEarlierBuild() {
        // Build 14 drops the mark: it sends this device's GPS positions back without it, here with a
        // favorite it added, a map position on its offset map.
        let before = [beijing, paris]
        var current = before.map(converted)
        let expected = current + [converted(shanghai)]
        var list = current + [shanghai]
        for _ in 0..<3 {
            let result = MapPositions.fromICloud(list.map(entry), marked: false, current: current.map(entry),
                                                 before: before.map(entry), convert: toGPS)
            // Never converted twice, however often it comes back.
            assertSame(result, expected)
            // Taken over here, and passed back unchanged.
            current = expected
            list = expected
        }
    }

    func testOldMapPositionsMarkedByADeviceWithoutOffset() {
        // A device whose map is not offset took over the old list as it was and sent it with the mark,
        // with a favorite of its own, a GPS position.
        let before = [beijing, paris]
        let current = before.map(converted)
        let result = MapPositions.fromICloud((before + [shanghai]).map(entry), marked: true,
                                             current: current.map(entry), before: before.map(entry), convert: toGPS)
        assertSame(result, current + [shanghai])
    }

    func testAMarkedListOfGPSPositions() {
        let current = [beijing, paris].map(converted)
        let result = MapPositions.fromICloud((current + [shanghai]).map(entry), marked: true,
                                             current: current.map(entry), before: [beijing, paris].map(entry),
                                             convert: toGPS)
        assertSame(result, current + [shanghai])
    }

    func testOutsideMainlandNothingChanges() {
        let list = [paris, hongKong]
        for marked in [false, true] {
            assertSame(MapPositions.fromICloud(list.map(entry), marked: marked, current: [], before: [], convert: toGPS), list)
        }
    }

    func testPointsOfAStoredList() throws {
        let data = try JSONEncoder().encode([beijing, paris])
        XCTAssertEqual(MapPositions.points(in: data).count, 2)
        XCTAssertTrue(MapPositions.points(in: Data("{}".utf8)).isEmpty)
        XCTAssertTrue(ChinaOffset.mayBeInMainland(GeoPoint(latitude: beijing.latitude, longitude: beijing.longitude)))
        XCTAssertFalse(ChinaOffset.mayBeInMainland(GeoPoint(latitude: paris.latitude, longitude: paris.longitude)))
    }
}
