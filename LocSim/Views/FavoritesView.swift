import LocSimCore
import SwiftUI
import UniformTypeIdentifiers

// Equatable: the map screen redraws on every resend and would otherwise rebuild this list with it.
struct FavoritesView: View, Equatable {
    @EnvironmentObject private var favorites: FavoriteList
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var renaming: Favorite?
    @State private var newName = ""
    @State private var copied = 0
    @State private var exportFailed = false
    @State private var importing = false
    // Held here, so the button that closes the sheet can step aside while the list is edited.
    @State private var editMode: EditMode = .inactive
    @AppStorage(SettingsKey.haptics) private var haptics = true
    @State private var part = Part.places
    @State private var removing: Favorite?
    let onSelect: (Favorite) -> Void
    let onStartRoute: (SavedRoute) -> Void

    enum Part: Hashable {
        case places
        case routes
    }

    nonisolated static func == (lhs: FavoritesView, rhs: FavoritesView) -> Bool { true }

    var body: some View {
        NavigationStack {
            withToolbar(Group {
                if part == .routes {
                    SavedRoutesList(onStart: onStartRoute)
                } else if favorites.items.isEmpty {
                    ContentUnavailableView {
                        Label("No Favorites", systemImage: "star")
                    } description: {
                        Text("Save a place with the star next to its coordinates, or import a GPX file.")
                    } actions: {
                        Button("Import GPX File") { importing = true }
                    }
                } else {
                    list
                }
            })
            .modifier(TopBar {
                // Glass, like the way picker of Move Here: the system's solid white selection stood
                // out on the half open sheet in dark mode.
                GlassSegments(title: "Show", selection: $part, options: [
                    (value: Part.places, label: "Places"),
                    (value: Part.routes, label: "Routes"),
                ])
                .padding(.horizontal)
                .padding(.vertical, 8)
                .disabled(editMode.isEditing)
            })
            .navigationTitle("Favorites")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: favorites.items.isEmpty) { _, empty in
                if empty { editMode = .inactive }
            }
            // Inside the stack: a value set outside it does not reach the list and the edit button.
            .environment(\.editMode, $editMode)
            .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Save") { rename() }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
            .alert(
                removing.map { String(localized: "Remove “\($0.name)” from favorites?") } ?? "",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                presenting: removing
            ) { favorite in
                Button("Remove", role: .destructive) {
                    favorites.items.removeAll { $0.id == favorite.id }
                    AccessibilityNotification.Announcement(String(localized: "Favorite removed")).post()
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Export Failed", isPresented: $exportFailed) {
                Button("OK", role: .cancel) {}
            }
            // The map screen closes this sheet and shows what the file holds.
            .fileImporter(isPresented: $importing, allowedContentTypes: [.gpx, .xml]) { result in
                if case .success(let url) = result { GPXImport.shared.open(url) }
            }
        }
        // Scene changes report keyboard frames without a keyboard, which would shift the rows.
        .ignoresSafeArea(.keyboard)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // On iOS 26 the bar puts neighbouring buttons on one piece of glass; a spacer gives Export its own.
    @ViewBuilder
    private func withToolbar(_ content: some View) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            content.toolbar {
                editItem
                // EditButton shows "Done" while editing; a second "Done" would close the sheet.
                if !editMode.isEditing {
                    if hasPlaces {
                        ToolbarItem(placement: .topBarTrailing) { transferMenu }
                        ToolbarSpacer(.fixed, placement: .topBarTrailing)
                    }
                    ToolbarItem(placement: .topBarTrailing) { doneButton }
                }
            }
        } else {
            content.toolbar { toolbarItems }
        }
        #else
        content.toolbar { toolbarItems }
        #endif
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        editItem
        // EditButton shows "Done" while editing; a second "Done" would close the sheet.
        if !editMode.isEditing {
            if hasPlaces {
                ToolbarItem(placement: .topBarTrailing) { transferMenu }
            }
            ToolbarItem(placement: .topBarTrailing) { doneButton }
        }
    }

    /// Edit and Export belong to the places; routes have their own actions in each row.
    private var hasPlaces: Bool { part == .places && !favorites.items.isEmpty }

    @ToolbarContentBuilder
    private var editItem: some ToolbarContent {
        if hasPlaces {
            ToolbarItem(placement: .topBarLeading) { EditButton() }
        }
    }

    /// Export and import in one button, so the bar keeps room for the title.
    private var transferMenu: some View {
        Menu {
            Button {
                share { try FavoriteExport.all(favorites.items) }
            } label: {
                Label("Export Favorites", systemImage: "square.and.arrow.up")
            }
            Button {
                importing = true
            } label: {
                Label("Import GPX File", systemImage: "square.and.arrow.down")
            }
        } label: {
            Label("Export or Import", systemImage: "square.and.arrow.up.on.square")
        }
    }

    private var doneButton: some View {
        Button("Done") { dismiss() }
            .fontWeight(.semibold)
    }

    private var list: some View {
        List {
            ForEach(favorites.items) { favorite in
                Button {
                    onSelect(favorite)
                } label: {
                    row(favorite)
                }
                .buttonStyle(.plain)
                // The sheet's own glass, except while editing: a row lifted to reorder showed as a
                // dark rectangle without a background of its own.
                .listRowBackground(editMode.isEditing ? Color(.secondarySystemGroupedBackground) : nil)
                // No full swipe, and Remove asks first, as the star and saved routes do: a removed
                // favorite also goes from the other devices through iCloud.
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        removing = favorite
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                    Button {
                        newName = favorite.name
                        renaming = favorite
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    .tint(.orange)
                }
                .contextMenu {
                    Button {
                        copy(favorite)
                    } label: {
                        Label("Copy Coordinates", systemImage: "doc.on.doc")
                    }
                    Button {
                        share { try FavoriteExport.one(favorite) }
                    } label: {
                        Label("Share…", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        newName = favorite.name
                        renaming = favorite
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        removing = favorite
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                }
                // Rename and Remove come with the swipe actions; copying and sharing are only in the menu.
                .accessibilityAction(named: "Copy Coordinates") {
                    copy(favorite)
                }
                .accessibilityAction(named: "Share…") {
                    share { try FavoriteExport.one(favorite) }
                }
            }
            .onDelete { favorites.items.remove(atOffsets: $0) }
            .onMove { favorites.items.move(fromOffsets: $0, toOffset: $1) }
        }
        .listStyle(.insetGrouped)
        .sensoryFeedback(trigger: copied) { _, _ in haptics ? .success : nil }
    }

    private func row(_ favorite: Favorite) -> some View {
        HStack(spacing: 14) {
            PinGlyph(height: 26)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(favorite.name)
                    .foregroundStyle(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                Text(CoordinateParser.format(favorite.coordinate))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(CoordinateParser.spoken(favorite.coordinate))
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func copy(_ favorite: Favorite) {
        Clipboard.copy(CoordinateParser.format(favorite.coordinate))
        copied += 1
        AccessibilityNotification.Announcement(String(localized: "Coordinates copied")).post()
    }

    private func share(_ file: () throws -> URL) {
        do {
            ShareSheet.present(try file())
        } catch {
            exportFailed = true
        }
    }

    private func rename() {
        guard let target = renaming,
              let index = favorites.items.firstIndex(where: { $0.id == target.id }) else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { favorites.items[index].name = name }
        renaming = nil
    }
}

/// A bar above the list that rows scroll under: from iOS 26 with the soft edge the navigation bar
/// has, before that on the bar material, so rows never show through the switch.
private struct TopBar<Bar: View>: ViewModifier {
    @ViewBuilder let bar: () -> Bar

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            // Soft: the automatic style drew a hard grey band with a sharp lower edge on the
            // half open sheet in dark mode.
            content
                .safeAreaBar(edge: .top, spacing: 0) { bar() }
                .scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content.safeAreaInset(edge: .top, spacing: 0) { bar().background(.bar) }
        }
    }
}
