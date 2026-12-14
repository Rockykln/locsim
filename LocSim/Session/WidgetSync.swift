import CoreLocation
import Foundation
import WidgetKit

/// Keeps the Home Screen widget in step with the app. Writes only when something the widget
/// shows has changed, so resends in the background cause no widget reloads.
@MainActor
enum WidgetSync {
    private static var shown = WidgetSnapshot.load()

    static func setActive(name: String, at c: CLLocationCoordinate2D, since: Date) {
        let active = WidgetSnapshot.Place(
            id: shown.active?.id ?? UUID(), name: name, coordinate: CoordinateParser.format(c),
            spoken: CoordinateParser.spoken(c))
        guard shown.active?.name != name || shown.active?.coordinate != active.coordinate || shown.since != since
        else { return }
        shown.active = active
        shown.since = since
        shown.freshUntil = Date().addingTimeInterval(freshFor)
        publish()
    }

    /// Longer than the Live Activity's: every renewal reloads the widget, which iOS limits.
    static let freshFor: TimeInterval = 3600

    /// Like the Live Activity: outdated from then on unless LocSim renews it.
    static func markStale(after seconds: TimeInterval) {
        guard shown.active != nil else { return }
        shown.freshUntil = Date().addingTimeInterval(seconds)
        publish()
    }

    static func keepFresh() {
        guard shown.active != nil, (shown.freshUntil?.timeIntervalSinceNow ?? 0) < freshFor / 2 else { return }
        markStale(after: freshFor)
    }

    static func clearActive() {
        guard shown.active != nil else { return }
        shown.active = nil
        shown.since = nil
        shown.freshUntil = nil
        publish()
    }

    /// The widget lists the most used favorites first, like the Home Screen quick actions.
    static func setFavorites(_ favorites: [Favorite]) {
        func place(_ favorite: Favorite) -> WidgetSnapshot.Place {
            WidgetSnapshot.Place(
                id: favorite.id, name: favorite.name, coordinate: CoordinateParser.format(favorite.coordinate),
                spoken: CoordinateParser.spoken(favorite.coordinate))
        }
        let ranked = FavoriteUsage.ranked(favorites).prefix(3).map(place)
        let catalog = favorites.map(place)
        guard ranked != shown.favorites || catalog != shown.catalog else { return }
        shown.favorites = ranked
        shown.catalog = catalog
        publish()
    }

    /// Asks the widget to read the snapshot again, also when nothing changed: a reload asked for
    /// in the background may never have happened. Free while LocSim is in the foreground.
    static func reload() {
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.kind)
    }

    private static func publish() {
        shown.save()
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.kind)
        if #available(iOS 26.0, *) {
            ControlCenter.shared.reloadControls(ofKind: WidgetSnapshot.toggleKind)
        }
        // The quick actions show the same: Clear while simulating and the most used favorites.
        // iOS may end LocSim in the background before the scene resigns again. Deferred: the
        // session calls this from its own init, and the quick actions read the session.
        Task { @MainActor in QuickActions.refresh() }
    }

    /// A tap on a favorite in the widget: show it on the map and set it.
    static func open(_ url: URL) {
        guard url.scheme == "locsim", url.host == "favorite", let id = UUID(uuidString: url.lastPathComponent),
              let favorite = FavoriteList.shared.items.first(where: { $0.id == id }) else { return }
        ExternalRequests.shared.post(
            .set(latitude: favorite.coordinate.latitude, longitude: favorite.coordinate.longitude, name: favorite.name))
    }
}
