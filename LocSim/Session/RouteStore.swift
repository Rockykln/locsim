import Foundation
import LocSimCore
import os

/// What a list of saved routes shows, without the path: a route can have tens of thousands of points.
struct RouteSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    let created: Date
    var modified: Date
    let mode: SavedRoute.Mode
    let origin: String?
    let destination: String?
    let length: Double
    /// Seconds at the speed it was saved with.
    let duration: Double

    init(_ route: SavedRoute) {
        id = route.id
        name = route.name
        created = route.created
        modified = route.modified
        mode = route.mode
        origin = route.origin
        destination = route.destination
        length = route.length
        duration = route.duration
    }
}

/// Saved routes, one file each in Application Support/Routes, so one damaged file never costs
/// the others. Included in the device's backups. A file that cannot be read is moved to
/// Routes/Unreadable and never written over or deleted; a route deleted on another device goes
/// to Routes/RemovedByICloud until it is restored.
@MainActor
final class RouteStore: ObservableObject {
    static let shared = RouteStore()
    /// More would make the list long to scroll and the folder large; a testing tool needs fewer.
    static let limit = 100

    enum AddResult: Equatable {
        case added
        case full
        case failed
    }

    /// Newest first.
    @Published private(set) var items: [RouteSummary] = []
    /// Files moved aside because they could not be read.
    @Published private(set) var unreadable = 0
    /// Routes that iCloud removed here because they were deleted on another device.
    @Published private(set) var removedByICloud = 0
    @Published private(set) var isLoaded = false

    private let folder: URL
    nonisolated private static let log = Logger(subsystem: "com.rockykln.locsim", category: "Routes")

    init(folder: URL? = nil) {
        self.folder = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Routes", isDirectory: true)
        if Demo.isOn {
            items = Demo.routes.map(RouteSummary.init)
            isLoaded = true
            return
        }
        loading = Task {
            await reload()
            RouteSync.shared.start()
        }
    }

    /// The first read of the folder; changes wait for it, so it cannot drop a route added meanwhile.
    private var loading: Task<Void, Never>?

    /// Reads the folder again. Files that cannot be opened yet, e.g. before the first unlock
    /// after a restart, are left alone and show up at the next reload.
    func reload() async {
        guard !Demo.isOn else { return }
        let folder = self.folder
        let found = await Task.detached(priority: .utility) { Self.readAll(in: folder) }.value
        items = found.routes.sorted { $0.created > $1.created }
        unreadable = found.unreadable
        removedByICloud = found.removed
        isLoaded = true
        listChanged()
    }

    var isFull: Bool { items.count >= Self.limit }

    func becameActive() {
        guard isLoaded else { return }
        RouteSync.shared.becameActive()
    }

    /// For Shortcuts, which may run right after launch.
    func waitUntilLoaded() async { await loading?.value }

    /// So Siri knows the route names in "Start … in LocSim".
    private func listChanged() {
        LocSimShortcuts.updateAppShortcutParameters()
    }

    /// The whole route, read from its file; nil if it is gone or cannot be read.
    func route(_ id: UUID) async -> SavedRoute? {
        if Demo.isOn { return Demo.routes.first { $0.id == id } }
        let url = file(id)
        return await Task.detached(priority: .userInitiated) { Self.read(url) }.value
    }

    func add(_ route: SavedRoute) async -> AddResult {
        guard !Demo.isOn else { return .failed }
        await loading?.value
        guard !isFull else { return .full }
        let url = file(route.id)
        let folder = self.folder
        let written = await Task.detached(priority: .userInitiated) { Self.write(route, to: url, in: folder) }.value
        guard written else { return .failed }
        items.removeAll { $0.id == route.id }
        items.insert(RouteSummary(route), at: 0)
        listChanged()
        RouteSync.shared.localSave(route.id)
        return .added
    }

    /// Only the name changes; the path stays as it is in the file.
    func rename(_ id: UUID, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Demo.isOn, !name.isEmpty else { return }
        await loading?.value
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let url = file(id)
        let folder = self.folder
        let now = Date()
        let written = await Task.detached(priority: .userInitiated) { () -> Bool in
            // A file that cannot be read stays as it is.
            guard var route = Self.read(url) else { return false }
            route.name = name
            route.modified = now
            return Self.write(route, to: url, in: folder)
        }.value
        guard written, index < items.count, items[index].id == id else { return }
        items[index].name = name
        items[index].modified = now
        listChanged()
        RouteSync.shared.localSave(id)
    }

    func delete(_ id: UUID) {
        guard !Demo.isOn else { return }
        do {
            try FileManager.default.removeItem(at: file(id))
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Already gone.
        } catch {
            Self.log.error("delete failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        items.removeAll { $0.id == id }
        listChanged()
        RouteSync.shared.localDelete(id)
    }

    // MARK: - iCloud

    /// A route from iCloud, written without sending it back. False when the one here is newer.
    func applyFromICloud(_ route: SavedRoute) async -> Bool {
        await loading?.value
        if let local = items.first(where: { $0.id == route.id }), local.modified > route.modified { return false }
        let url = file(route.id)
        let folder = self.folder
        guard await Task.detached(priority: .utility, operation: { Self.write(route, to: url, in: folder) }).value
        else { return true }
        items.removeAll { $0.id == route.id }
        let index = items.firstIndex { $0.created < route.created } ?? items.endIndex
        items.insert(RouteSummary(route), at: index)
        listChanged()
        return true
    }

    /// Deleted on another device: moved aside here, never deleted.
    func removeByICloud(_ id: UUID) async {
        await loading?.value
        let url = file(id)
        let removed = removedFolder
        let moved = await Task.detached(priority: .utility) { () -> Bool in
            guard FileManager.default.fileExists(atPath: url.path) else { return true }
            do {
                try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
                let target = removed.appendingPathComponent(url.lastPathComponent)
                // An older copy of the same route, removed before, makes room.
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: url, to: target)
                return true
            } catch {
                Self.log.error("could not move a route removed by iCloud: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }.value
        guard moved else { return }
        items.removeAll { $0.id == id }
        removedByICloud = Self.count(in: removed)
        listChanged()
    }

    /// Puts the routes iCloud removed back in the list, which sends them to iCloud again.
    func restoreRemovedByICloud() async {
        guard !Demo.isOn else { return }
        await loading?.value
        let folder = self.folder
        let removed = removedFolder
        let restored = await Task.detached(priority: .userInitiated) { () -> [UUID] in
            let files = (try? FileManager.default.contentsOfDirectory(at: removed, includingPropertiesForKeys: nil)) ?? []
            var ids: [UUID] = []
            for url in files where url.pathExtension == "json" {
                let target = folder.appendingPathComponent(url.lastPathComponent)
                // Saved again meanwhile: the copy in the list is the newer one.
                if FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                guard (try? FileManager.default.moveItem(at: url, to: target)) != nil else { continue }
                if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) { ids.append(id) }
            }
            return ids
        }.value
        await reload()
        for id in restored { RouteSync.shared.localSave(id) }
    }

    private var removedFolder: URL { folder.appendingPathComponent("RemovedByICloud", isDirectory: true) }

    private func file(_ id: UUID) -> URL {
        folder.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    // MARK: - Files, off the main thread

    private struct Found: Sendable {
        let routes: [RouteSummary]
        let unreadable: Int
        let removed: Int
    }

    nonisolated private static func count(in folder: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).count
    }

    nonisolated private static func readAll(in folder: URL) -> Found {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var summaries: [RouteSummary] = []
        var failed = 0
        for url in files where url.pathExtension == "json" {
            // Not readable at all (locked, or gone meanwhile): left as it is.
            guard let data = try? Data(contentsOf: url) else { continue }
            if let route = try? JSONDecoder().decode(SavedRoute.self, from: data),
               url.deletingPathExtension().lastPathComponent == route.id.uuidString {
                summaries.append(RouteSummary(route))
            } else {
                moveAside(url, in: folder)
                failed += 1
            }
        }
        // Moved aside earlier and still there: the count stays visible until they are gone.
        let aside = count(in: folder.appendingPathComponent("Unreadable", isDirectory: true))
        let removed = count(in: folder.appendingPathComponent("RemovedByICloud", isDirectory: true))
        return Found(routes: summaries, unreadable: max(failed, aside), removed: removed)
    }

    nonisolated private static func read(_ url: URL) -> SavedRoute? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SavedRoute.self, from: data)
    }

    nonisolated private static func write(_ route: SavedRoute, to url: URL, in folder: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(route)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log.error("write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Keeps the file under a new name that no later write can take.
    nonisolated private static func moveAside(_ url: URL, in folder: URL) {
        let aside = folder.appendingPathComponent("Unreadable", isDirectory: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let target = aside.appendingPathComponent("\(stamp)-\(url.lastPathComponent)")
        do {
            try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: target)
        } catch {
            log.error("could not move an unreadable route aside: \(error.localizedDescription, privacy: .public)")
        }
    }
}
