import LocSimCore
import SwiftUI

extension SavedRoute.Mode {
    init(_ mode: RoutePlayer.Mode) {
        self = SavedRoute.Mode(rawValue: mode.rawValue) ?? .straight
    }
}

extension RoutePlayer.Mode {
    init(_ mode: SavedRoute.Mode) {
        self = RoutePlayer.Mode(rawValue: mode.rawValue) ?? .straight
    }
}

enum RouteName {
    /// "Office → Station", or the one name there is, or the date.
    static func suggestion(origin: String?, destination: String?) -> String {
        let origin = origin?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let destination = destination?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        switch (origin, destination) {
        case let (from?, to?) where from != to:
            return "\(from) → \(to)"
        case let (_, to?):
            return to
        case let (from?, nil):
            return from
        default:
            return String(localized: "Route, \(Date.now.formatted(date: .abbreviated, time: .shortened))",
                          comment: "Name suggested for a saved route without place names, e.g. Route, 15 Dec 2026 at 14:20")
        }
    }
}

extension RouteName {
    /// "Name", or "Name 2", "Name 3" … when the list has it already, so suggestions can be told apart.
    static func unique(_ name: String, among names: [String]) -> String {
        let taken = Set(names)
        guard taken.contains(name) else { return name }
        var number = 2
        while taken.contains("\(name) \(number)") { number += 1 }
        return "\(name) \(number)"
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

extension View {
    /// Asks for a name, then saves what `make` returns. Used by Move Here, the route bar and GPX tracks.
    func saveRoutePrompt(
        isPresented: Binding<Bool>, suggestion: String, make: @escaping (String) -> SavedRoute?,
        onSaved: @escaping (UUID) -> Void = { _ in }
    ) -> some View {
        modifier(SaveRoutePrompt(isPresented: isPresented, suggestion: suggestion, make: make, onSaved: onSaved))
    }
}

private struct SaveRoutePrompt: ViewModifier {
    @Binding var isPresented: Bool
    let suggestion: String
    let make: (String) -> SavedRoute?
    /// Gets the id of the saved route.
    let onSaved: (UUID) -> Void
    @State private var name = ""
    @State private var problem: RouteStore.AddResult?

    func body(content: Content) -> some View {
        content
            .alert("Save Route", isPresented: $isPresented) {
                TextField("Name", text: $name)
                Button("Save") { save() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("A saved route plays the same way again, under Favorites > Routes.")
            }
            .alert(problemTitle, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problemMessage)
            }
            .onChange(of: isPresented) { _, shown in
                if shown { name = RouteName.unique(suggestion, among: RouteStore.shared.items.map(\.name)) }
            }
    }

    private var problemTitle: String {
        problem == .full ? String(localized: "Too Many Routes") : String(localized: "Route Not Saved")
    }

    private var problemMessage: String {
        guard problem == .full else {
            return String(localized: "LocSim could not save the route. Check that there is free storage, then try again.")
        }
        let count = RouteStore.shared.items.count
        // Routes from other devices through iCloud are all kept, so there can be more than the limit.
        guard count > RouteStore.limit else {
            return String(localized: "LocSim keeps up to \(RouteStore.limit) routes. Delete one under Favorites > Routes to save this one.")
        }
        return String(localized: "LocSim keeps up to \(RouteStore.limit) routes, and there are \(count). Delete \(count - RouteStore.limit + 1) under Favorites > Routes to save this one.",
                      comment: "Save Route: more routes than the limit came from iCloud, e.g. up to 100 routes, there are 140, delete 41")
    }

    private func save() {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = RouteName.unique(suggestion, among: RouteStore.shared.items.map(\.name))
        guard let route = make(typed.isEmpty ? fallback : typed) else {
            problem = .failed
            return
        }
        Task { @MainActor in
            let result = await RouteStore.shared.add(route)
            if result == .added {
                onSaved(route.id)
                RouteSpeech.announce(String(localized: "Route saved", comment: "VoiceOver after a route was saved"))
            } else {
                problem = result
            }
        }
    }
}
