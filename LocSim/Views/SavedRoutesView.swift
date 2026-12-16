import CoreLocation
import LocSimCore
import MapKit
import SwiftUI

extension SavedRoute {
    /// Plays like a GPX track: its first point is set, then it moves along.
    var trackStart: TrackStart {
        TrackStart(path: path, profile: profile, recorded: automaticProfile, factor: factor, name: name,
                   mode: RoutePlayer.Mode(mode), origin: origin, destination: destination, savedID: id)
    }
}

extension SavedRoute.Mode {
    var title: String {
        switch self {
        case .straight: return String(localized: "Straight Line")
        case .driving: return String(localized: "By Car")
        case .walking: return String(localized: "On Foot")
        case .track: return String(localized: "GPX Track")
        }
    }

    var symbol: String {
        switch self {
        case .straight: return "arrow.up.right"
        case .driving: return "car.fill"
        case .walking: return "figure.walk"
        case .track: return "point.bottomleft.forward.to.point.topright.scurvepath"
        }
    }
}

/// The Routes part of Favorites: saved routes, newest first.
struct SavedRoutesList: View {
    @ObservedObject private var store = RouteStore.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var renaming: RouteSummary?
    @State private var newName = ""
    @State private var deleting: RouteSummary?
    @State private var shareFailed = false
    let onStart: (SavedRoute) -> Void

    var body: some View {
        Group {
            if !store.isLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.items.isEmpty {
                ContentUnavailableView {
                    Label("No Routes", systemImage: SavedRoute.Mode.track.symbol)
                } description: {
                    Text("Save a route in Move Here, from the route bar while it runs, or when you open a GPX track.")
                } actions: {
                    if store.unreadable > 0 { unreadableText }
                }
            } else {
                list
            }
        }
        .routeActions(renaming: $renaming, newName: $newName, deleting: $deleting, shareFailed: $shareFailed)
    }

    private var unreadableText: Text {
        Text("\(store.unreadable) saved routes could not be read. LocSim keeps their files and does not show them.")
    }

    private var list: some View {
        List {
            Section {
                ForEach(store.items) { summary in
                    NavigationLink {
                        SavedRouteDetail(id: summary.id, onStart: onStart)
                    } label: {
                        row(summary)
                    }
                    // No full swipe, as for places: a long swipe would delete without asking.
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleting = summary
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        Button {
                            newName = summary.name
                            renaming = summary
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        .tint(.orange)
                    }
                    .contextMenu {
                        Button {
                            start(summary.id)
                        } label: {
                            Label("Start Route", systemImage: "play.fill")
                        }
                        Button {
                            share(summary.id)
                        } label: {
                            Label("Share as GPX…", systemImage: "square.and.arrow.up")
                        }
                        Button {
                            newName = summary.name
                            renaming = summary
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            deleting = summary
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .accessibilityAction(named: "Start Route") { start(summary.id) }
                    .accessibilityAction(named: "Share as GPX…") { share(summary.id) }
                }
            } footer: {
                if store.unreadable > 0 { unreadableText }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func row(_ summary: RouteSummary) -> some View {
        HStack(spacing: 14) {
            Image(systemName: summary.mode.symbol)
                .font(.body)
                .foregroundStyle(.tint)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.name)
                    .foregroundStyle(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                Text(RouteDetailText.line(summary))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 44)
        .padding(.vertical, 2)
    }

    private func start(_ id: UUID) {
        Task { @MainActor in
            if let route = await store.route(id) { onStart(route) }
        }
    }

    private func share(_ id: UUID) {
        Task { @MainActor in
            do {
                guard let route = await store.route(id) else { throw CocoaError(.fileReadCorruptFile) }
                ShareSheet.present(try FavoriteExport.route(route))
            } catch {
                shareFailed = true
            }
        }
    }
}

enum RouteDetailText {
    /// "12.3 km · 25 min · By Car"
    static func line(_ summary: RouteSummary) -> String {
        [RouteText.distance(summary.length), RouteText.duration(summary.duration), summary.mode.title]
            .joined(separator: " · ")
    }

    static func speed(_ route: SavedRoute) -> String {
        if let speed = route.speed { return RouteText.speed(metersPerSecond: speed, RouteText.unit) }
        guard route.mode == .track else { return String(localized: "Automatic") }
        switch route.factor {
        case 2: return String(localized: "As Recorded, 2× Faster")
        case 4: return String(localized: "As Recorded, 4× Faster")
        default: return String(localized: "As Recorded")
        }
    }
}

/// Rename, delete and the export error, shared by the list and a route's own page.
private extension View {
    func routeActions(
        renaming: Binding<RouteSummary?>, newName: Binding<String>, deleting: Binding<RouteSummary?>,
        shareFailed: Binding<Bool>, onDeleted: @escaping () -> Void = {}
    ) -> some View {
        alert("Rename", isPresented: Binding(get: { renaming.wrappedValue != nil },
                                             set: { if !$0 { renaming.wrappedValue = nil } })) {
            TextField("Name", text: newName)
            Button("Save") {
                if let target = renaming.wrappedValue {
                    let name = newName.wrappedValue
                    Task { await RouteStore.shared.rename(target.id, to: name) }
                }
                renaming.wrappedValue = nil
            }
            Button("Cancel", role: .cancel) { renaming.wrappedValue = nil }
        }
        // An alert like the other questions before deleting; a dialog would show as a narrow popover in a list.
        .alert(
            deleting.wrappedValue.map { String(localized: "Delete “\($0.name)”?") } ?? "",
            isPresented: Binding(get: { deleting.wrappedValue != nil }, set: { if !$0 { deleting.wrappedValue = nil } }),
            presenting: deleting.wrappedValue
        ) { target in
            Button("Delete Route", role: .destructive) {
                Task { await RouteStore.shared.delete(target.id) }
                deleting.wrappedValue = nil
                onDeleted()
            }
            Button("Cancel", role: .cancel) { deleting.wrappedValue = nil }
        }
        .alert("Export Failed", isPresented: shareFailed) {
            Button("OK", role: .cancel) {}
        }
    }
}

/// One saved route: the way on a map, its numbers, and Start.
struct SavedRouteDetail: View {
    @ObservedObject private var store = RouteStore.shared
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    let onStart: (SavedRoute) -> Void

    @State private var route: SavedRoute?
    @State private var missing = false
    @State private var renaming: RouteSummary?
    @State private var newName = ""
    @State private var deleting: RouteSummary?
    @State private var shareFailed = false
    @EnvironmentObject private var favorites: FavoriteList
    @AppStorage(SettingsKey.haptics) private var haptics = true
    @State private var copied = 0
    /// The end point a long press adds to the favorites, and the name typed for it.
    @State private var naming: CLLocationCoordinate2D?
    @State private var favoriteName = ""

    private var summary: RouteSummary? { store.items.first { $0.id == id } }

    /// The route as loaded, with a name changed on this page since.
    private func current(_ route: SavedRoute) -> SavedRoute {
        var route = route
        if let summary { route.name = summary.name }
        return route
    }

    var body: some View {
        List {
            if let route {
                Section {
                    RouteMapPreview(route: route)
                        .frame(height: 220)
                        .listRowInsets(EdgeInsets())
                }
                Section {
                    LabeledContent("Distance", value: RouteText.distance(route.length))
                    LabeledContent("Duration", value: RouteText.duration(route.duration))
                    LabeledContent("Speed", value: RouteDetailText.speed(route))
                    if let start = route.path.start?.coordinate {
                        endPoint("Starting Point", name: route.origin, at: start)
                    }
                    if let end = route.path.end?.coordinate {
                        endPoint("Destination", name: route.destination, at: end)
                    }
                    LabeledContent("Saved", value: route.created.formatted(date: .abbreviated, time: .shortened))
                }
                Section {
                    Button {
                        onStart(current(route))
                    } label: {
                        Label("Start Route", systemImage: "play.fill")
                    }
                    Button {
                        do {
                            ShareSheet.present(try FavoriteExport.route(current(route)))
                        } catch {
                            shareFailed = true
                        }
                    } label: {
                        Label("Share as GPX…", systemImage: "square.and.arrow.up")
                    }
                    if let summary {
                        Button {
                            newName = summary.name
                            renaming = summary
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                    }
                } footer: {
                    Text("Start Route sets the first point of the route, then moves along it.")
                }
                if let summary {
                    Section {
                        Button(role: .destructive) {
                            deleting = summary
                        } label: {
                            Label("Delete Route", systemImage: "trash")
                        }
                    }
                }
            } else if missing {
                ContentUnavailableView("Can't Open Route", systemImage: "exclamationmark.triangle",
                                       description: Text("The file of this route is gone or cannot be read."))
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(summary?.name ?? route?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            route = await store.route(id)
            missing = route == nil
        }
        .sensoryFeedback(trigger: copied) { _, _ in haptics ? .success : nil }
        .alert("Save favorite", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $favoriteName)
            Button("Save") { saveFavorite() }
            Button("Cancel", role: .cancel) {}
        }
        .routeActions(renaming: $renaming, newName: $newName, deleting: $deleting, shareFailed: $shareFailed,
                      onDeleted: { dismiss() })
    }
}

extension SavedRouteDetail {
    /// Start or end by name; the coordinates show only in the menu of a long press, which copies
    /// them or adds the point to the favorites.
    private func endPoint(_ title: LocalizedStringKey, name: String?, at c: CLLocationCoordinate2D) -> some View {
        LabeledContent {
            Text(name ?? String(localized: "Dropped pin"))
                .multilineTextAlignment(.trailing)
        } label: {
            Text(title)
        }
        .contentShape(Rectangle())
        .contextMenu {
            Section {
                menuItems(name: name, at: c)
            } header: {
                Text(verbatim: CoordinateParser.format(c))
            }
        }
        .accessibilityAction(named: "Copy Coordinates") { copy(c) }
    }

    @ViewBuilder
    private func menuItems(name: String?, at c: CLLocationCoordinate2D) -> some View {
        Button {
            copy(c)
        } label: {
            Label("Copy Coordinates", systemImage: "doc.on.doc")
        }
        if favorites.favorite(at: c) == nil {
            Button {
                favoriteName = name ?? ""
                naming = c
            } label: {
                Label("Add to Favorites", systemImage: "star")
            }
        }
    }

    private func copy(_ c: CLLocationCoordinate2D) {
        Clipboard.copy(CoordinateParser.format(c))
        copied += 1
        AccessibilityNotification.Announcement(String(localized: "Coordinates copied")).post()
    }

    /// As with the star on the map: without a name, the coordinates are the name.
    private func saveFavorite() {
        guard let c = naming else { return }
        naming = nil
        guard favorites.favorite(at: c) == nil else { return }
        let name = favoriteName.trimmingCharacters(in: .whitespacesAndNewlines)
        favorites.items.append(Favorite(name: name.isEmpty ? CoordinateParser.format(c) : name,
                                        latitude: c.latitude, longitude: c.longitude))
        AccessibilityNotification.Announcement(String(localized: "Added to favorites")).post()
    }
}

/// The way with a dot at the start and the pin at the end; only to look at.
private struct RouteMapPreview: View {
    let route: SavedRoute

    var body: some View {
        let path = route.path
        let line = path.simplified().map(\.coordinate)
        Map(initialPosition: .automatic, interactionModes: []) {
            MapPolyline(coordinates: line)
                .stroke(.tint, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            if let start = path.start?.coordinate {
                Annotation("", coordinate: start) {
                    Circle()
                        .fill(.white)
                        .frame(width: 12, height: 12)
                        .overlay(Circle().stroke(.tint, lineWidth: 3))
                }
            }
            if let end = path.end?.coordinate {
                Annotation("", coordinate: end, anchor: .bottom) {
                    PinGlyph(height: 26)
                }
            }
        }
        .accessibilityHidden(true)
    }
}
