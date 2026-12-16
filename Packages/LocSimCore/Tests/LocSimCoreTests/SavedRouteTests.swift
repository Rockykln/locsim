import XCTest
@testable import LocSimCore

final class SavedRouteTests: XCTestCase {
    private let start = GeoPoint(latitude: 52.37, longitude: 4.88)

    /// A straight line north with a point every meter.
    private func line(meters: Int) -> RoutePath {
        RoutePath((0...meters).map { GeoPoint(latitude: start.latitude + Double($0) / 111_195, longitude: start.longitude) })
    }

    private func route(_ path: RoutePath, automatic: SpeedProfile? = nil, speed: Double? = 10) -> SavedRoute {
        SavedRoute(name: "Test", created: Date(timeIntervalSince1970: 1_800_000_000), mode: .driving,
                   origin: "Office", destination: "Station", path: path, automatic: automatic, speed: speed)!
    }

    func testStraightLineKeepsOnlyItsEnds() {
        let saved = route(line(meters: 1000))
        XCTAssertEqual(saved.points.count, 2)
        XCTAssertEqual(saved.length, 1000, accuracy: 1)
    }

    func testFewerThanTwoPointsIsNoRoute() {
        XCTAssertNil(SavedRoute(name: "", mode: .straight, origin: nil, destination: nil,
                                path: RoutePath([start]), automatic: nil, speed: 1))
    }

    func testTooManyPointsAreThinnedOut() {
        // A wave of ±50 m: at a tolerance of 1 m most of its 2000 points stay.
        let points = (0..<2000).map { i in
            GeoPoint(latitude: start.latitude + Double(i) * 2 / 111_195,
                     longitude: start.longitude + 50 * sin(Double(i) / 10) / 67_800)
        }
        let path = RoutePath(points)
        let saved = SavedRoute(name: "Wave", mode: .walking, origin: nil, destination: nil, path: path,
                               automatic: nil, speed: 1, maxPoints: 200)!
        XCTAssertLessThanOrEqual(saved.points.count, 200)
        XCTAssertGreaterThan(saved.points.count, 20)
        XCTAssertEqual(saved.points.first, path.start)
        XCTAssertEqual(saved.points.last, path.end)
    }

    func testStoredAndReadAgain() throws {
        let automatic = SpeedProfile([.init(start: 0, speed: 13.9), .init(start: 400, speed: 8.3)])
        var saved = route(line(meters: 1000), automatic: automatic, speed: nil)
        saved.factor = 3
        let data = try JSONEncoder().encode(saved)
        let read = try JSONDecoder().decode(SavedRoute.self, from: data)
        XCTAssertEqual(read.id, saved.id)
        XCTAssertEqual(read.name, "Test")
        XCTAssertEqual(read.mode, .driving)
        XCTAssertEqual(read.origin, "Office")
        XCTAssertEqual(read.destination, "Station")
        XCTAssertEqual(read.factor, 3)
        XCTAssertNil(read.speed)
        XCTAssertEqual(read.created, saved.created)
        XCTAssertEqual(read.points.count, saved.points.count)
        for (a, b) in zip(read.points, saved.points) {
            XCTAssertEqual(a.latitude, b.latitude, accuracy: 1e-7)
            XCTAssertEqual(a.longitude, b.longitude, accuracy: 1e-7)
        }
        XCTAssertEqual(read.profile.speed(at: 100), 13.9, accuracy: 0.01)
        XCTAssertEqual(read.profile.speed(at: 600), 8.3, accuracy: 0.01)
        XCTAssertEqual(read.length, saved.length, accuracy: 0.01)
    }

    func testChosenSpeedWinsOverAutomatic() {
        let saved = route(line(meters: 100), automatic: .constant(20), speed: 5)
        XCTAssertEqual(saved.profile.speed(at: 50), 5)
        XCTAssertEqual(saved.duration, 20, accuracy: 0.5)
    }

    func testNewerFormatIsNotRead() throws {
        let json = #"{"format":2,"id":"8C1E3F52-2B1C-4E43-9A4C-5A4F3B8E2D10","points":[50,7,50.1,7.1]}"#
        XCTAssertThrowsError(try JSONDecoder().decode(SavedRoute.self, from: Data(json.utf8))) { error in
            XCTAssertEqual(error as? SavedRoute.NewerFormat, SavedRoute.NewerFormat(format: 2))
        }
        XCTAssertThrowsError(try SavedRoute.renamed(Data(json.utf8), to: "New", at: Date()))
    }

    func testRenameKeepsFieldsOfALaterVersion() throws {
        let json = #"{"format":1,"id":"8C1E3F52-2B1C-4E43-9A4C-5A4F3B8E2D10","name":"Old","created":0,"modified":0,"mode":"walking","points":[50,7,50.1,7.1],"factor":1,"later":{"kept":true}}"#
        let date = Date(timeIntervalSinceReferenceDate: 1000)
        let renamed = try SavedRoute.renamed(Data(json.utf8), to: "New", at: date)
        let route = try JSONDecoder().decode(SavedRoute.self, from: renamed)
        XCTAssertEqual(route.name, "New")
        XCTAssertEqual(route.modified, date)
        XCTAssertEqual(route.mode, .walking)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: renamed) as? [String: Any])
        XCTAssertEqual((object["later"] as? [String: Any])?["kept"] as? Bool, true)
    }

    func testOlderFileWithOnlyPointsStillLoads() throws {
        let json = #"{"points":[52.37,4.88,52.38,4.88]}"#
        let read = try JSONDecoder().decode(SavedRoute.self, from: Data(json.utf8))
        XCTAssertEqual(read.points.count, 2)
        XCTAssertEqual(read.mode, .straight)
        XCTAssertEqual(read.factor, 1)
        XCTAssertNil(read.automatic)
        XCTAssertGreaterThan(read.profile.speed(at: 0), 0)
    }

    func testFileWithoutUsablePointsFails() {
        let json = #"{"name":"Broken","points":[52.37,4.88]}"#
        XCTAssertThrowsError(try JSONDecoder().decode(SavedRoute.self, from: Data(json.utf8)))
    }

    func testGPXKeepsTheSpeeds() throws {
        let automatic = SpeedProfile([.init(start: 0, speed: 10), .init(start: 500, speed: 20)])
        // A path with a bend, so more than two points stay.
        let bend = GeoPoint(latitude: start.latitude + 500 / 111_195, longitude: start.longitude)
        let end = GeoPoint(latitude: bend.latitude, longitude: bend.longitude + 500 / 67_800)
        let saved = route(RoutePath([start, bend, end]), automatic: automatic, speed: nil)
        let document = try GPXReader.read(Data(saved.gpx().utf8))
        XCTAssertEqual(document.tracks.count, 1)
        XCTAssertEqual(document.tracks.first?.name, "Test")
        let plan = try XCTUnwrap(document.tracks.first.flatMap(TrackPlan.init))
        XCTAssertEqual(plan.length, saved.length, accuracy: 1)
        let recorded = try XCTUnwrap(plan.recorded())
        XCTAssertEqual(recorded.speed(at: 250), 10, accuracy: 0.1)
        XCTAssertEqual(recorded.speed(at: 750), 20, accuracy: 0.1)
    }

    func testGPXTimeStampsAreUTCWithMilliseconds() {
        XCTAssertEqual(GPXWriter.timeStamp(Date(timeIntervalSince1970: 1_800_000_000.25)), "2027-01-15T08:00:00.250Z")
    }
}
