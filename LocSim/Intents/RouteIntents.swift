import AppIntents
import CoreLocation
import Foundation
import LocSimCore

/// A saved route, as Shortcuts and Siri see it.
struct SavedRouteEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Saved Route")
    static let defaultQuery = SavedRouteQuery()

    let id: UUID
    let name: String
    let detail: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(detail)")
    }

    init(_ summary: RouteSummary) {
        id = summary.id
        name = summary.name
        detail = RouteDetailText.line(summary)
    }
}

// Enumerable: at most 100 routes, so Siri can choose among all of them itself.
struct SavedRouteQuery: EntityStringQuery, EnumerableEntityQuery {
    @MainActor
    func allEntities() async throws -> [SavedRouteEntity] {
        await RouteStore.shared.waitUntilLoaded()
        return RouteStore.shared.items.map(SavedRouteEntity.init)
    }

    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [SavedRouteEntity] {
        await RouteStore.shared.waitUntilLoaded()
        return RouteStore.shared.items.filter { identifiers.contains($0.id) }.map(SavedRouteEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [SavedRouteEntity] {
        await RouteStore.shared.waitUntilLoaded()
        return RouteStore.shared.items
            .filter { $0.name.localizedCaseInsensitiveContains(string) }
            .map(SavedRouteEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [SavedRouteEntity] {
        try await allEntities()
    }
}

/// Like Start Route under Favorites: the first point is set, then the route moves along.
struct StartSavedRouteIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Saved Route"
    static let description = IntentDescription(
        "Opens LocSim, sets the first point of a saved route and moves along it at the speed it was saved with.")
    static let openAppWhenRun = true

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }

    @Parameter(title: "Route", description: "A route the person saved in LocSim")
    var route: SavedRouteEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Start \(\.$route)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let saved = await RouteStore.shared.route(route.id), let start = saved.path.start?.coordinate else {
            throw LocationIntentError(String(localized: "This route is no longer saved in LocSim."))
        }
        let session = SimulationSession.shared
        // Checked before the Set, so the location does not move for a route that cannot start.
        if session.routeNeedsBackground {
            throw LocationIntentError(session.backgroundDenied
                ? String(localized: "To start a route, allow location access for LocSim in Settings.")
                : String(localized: "To start a route, turn on Keep Location in Background in LocSim’s settings."))
        }
        if session.routeRestLeft > 0 {
            throw LocationIntentError(RouteText.restHint(session.routeRestLeft))
        }
        let track = saved.trackStart
        try await LocationIntentRunner.set(start, name: track.startName)
        // The Set may still be finishing its bookkeeping.
        for _ in 0..<20 where !session.canStartRoute {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard await session.playTrack(track) else {
            throw LocationIntentError(String(localized: "The route did not start. Open LocSim to see why."))
        }
        return .result(dialog: "LocSim moves along \(saved.name).")
    }
}
