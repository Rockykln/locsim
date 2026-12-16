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
/// to Routes/RemovedByICloud until it is restored; a route a later version stored in a newer
/// format waits in Routes/FromNewerVersion for an update that can read it.
/// All file work runs one after the other on one queue, so a check and the write it allows
/// cannot be split by another change to the same file.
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
    /// Deleted here, until iCloud has the deletion: a change from iCloud meanwhile must not bring
    /// it back. After a restart RouteSync knows them from its pending deletions.
    private var deleted: Set<UUID> = []

    private let folder: URL
    nonisolated private static let log = Logger(subsystem: "com.rockykln.locsim", category: "Routes")
    nonisolated private static let io = DispatchQueue(label: "com.rockykln.locsim.routes", qos: .userInitiated)

    nonisolated private static func onIO<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            io.async { continuation.resume(returning: work()) }
        }
    }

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
        let found = await Self.onIO { Self.readAll(in: folder) }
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
        return await Self.onIO { Self.read(url) }
    }

    /// The route and its file as stored, for an upload that keeps fields of a later version.
    func stored(_ id: UUID) async -> (route: SavedRoute, data: Data)? {
        guard !Demo.isOn else { return nil }
        let url = file(id)
        return await Self.onIO { () -> (route: SavedRoute, data: Data)? in
            guard let data = try? Data(contentsOf: url),
                  let route = try? JSONDecoder().decode(SavedRoute.self, from: data) else { return nil }
            return (route, data)
        }
    }

    func add(_ route: SavedRoute) async -> AddResult {
        guard !Demo.isOn else { return .failed }
        await loading?.value
        guard !isFull else { return .full }
        let url = file(route.id)
        let folder = self.folder
        let written = await Self.onIO { Self.write(route, to: url, in: folder) }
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
        guard items.contains(where: { $0.id == id }) else { return }
        let url = file(id)
        let folder = self.folder
        let now = Date()
        let written = await Self.onIO { () -> Bool in
            // A file that cannot be read stays as it is. Changed in place: fields of a later
            // version, synced from another device, stay.
            guard let data = try? Data(contentsOf: url),
                  let renamed = try? SavedRoute.renamed(data, to: name, at: now) else { return false }
            return Self.write(renamed, to: url, in: folder)
        }
        // Found again by its id: the list may have changed while the file was written.
        guard written, let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].name = name
        items[index].modified = now
        listChanged()
        RouteSync.shared.localSave(id)
    }

    func delete(_ id: UUID) async {
        guard !Demo.isOn else { return }
        deleted.insert(id)
        let url = file(id)
        let removed = await Self.onIO { () -> Bool in
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already gone.
            } catch {
                Self.log.error("delete failed: \(error.localizedDescription, privacy: .public)")
                return false
            }
            return true
        }
        guard removed else {
            deleted.remove(id)
            return
        }
        items.removeAll { $0.id == id }
        listChanged()
        RouteSync.shared.localDelete(id)
    }

    // MARK: - iCloud

    enum Applied {
        case written
        /// The route here is newer: it goes up instead.
        case keptLocal
        /// Deleted here: the deletion goes up, nothing else.
        case deletedHere
        case failed
    }

    /// iCloud has the deletion: should the route be restored on another device, it comes back here too.
    func deletionSent(_ id: UUID) {
        deleted.remove(id)
    }

    /// A route from iCloud, written as it came, without sending it back.
    func applyFromICloud(_ route: SavedRoute, data: Data) async -> Applied {
        await loading?.value
        guard !deleted.contains(route.id) else { return .deletedHere }
        let url = file(route.id)
        let folder = self.folder
        let incoming = route.modified
        let (result, movedAside) = await Self.onIO { () -> (Applied, Bool) in
            // Compared with the file as it is now, after any rename that came first.
            if FileManager.default.fileExists(atPath: url.path) {
                // Not openable yet, e.g. before the first unlock: left as it is, as when the list is read.
                guard let stored = try? Data(contentsOf: url) else { return (.failed, false) }
                guard let local = try? JSONDecoder().decode(SavedRoute.self, from: stored) else {
                    // Damaged: kept aside rather than written over; if that fails, left as it is.
                    guard Self.moveAside(url, in: folder) else { return (.failed, false) }
                    return (Self.write(data, to: url, in: folder) ? .written : .failed, true)
                }
                if local.modified > incoming { return (.keptLocal, false) }
            }
            return (Self.write(data, to: url, in: folder) ? .written : .failed, false)
        }
        if movedAside { unreadable += 1 }
        guard result == .written else { return result }
        if deleted.contains(route.id) {
            // Deleted here while it was written.
            _ = await Self.onIO { try? FileManager.default.removeItem(at: url) }
            return .deletedHere
        }
        items.removeAll { $0.id == route.id }
        let index = items.firstIndex { $0.created < route.created } ?? items.endIndex
        items.insert(RouteSummary(route), at: index)
        listChanged()
        return .written
    }

    /// Stored by a later version in a format this one cannot read: kept for an update that can,
    /// and never sent from here, so this version cannot write over it in iCloud.
    func keepFromNewerVersion(_ id: UUID, data: Data) async {
        let target = newerFolder.appendingPathComponent(id.uuidString).appendingPathExtension("json")
        let newer = newerFolder
        _ = await Self.onIO { Self.write(data, to: target, in: newer) }
    }

    func isFromNewerVersion(_ id: UUID) async -> Bool {
        let target = newerFolder.appendingPathComponent(id.uuidString).appendingPathExtension("json")
        return await Self.onIO { FileManager.default.fileExists(atPath: target.path) }
    }

    /// Deleted on another device: moved aside here, never deleted.
    func removeByICloud(_ id: UUID) async {
        await loading?.value
        let url = file(id)
        let removed = removedFolder
        let moved = await Self.onIO { () -> Bool in
            guard FileManager.default.fileExists(atPath: url.path) else { return true }
            do {
                try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
                let target = removed.appendingPathComponent(url.lastPathComponent)
                // Removed once before: the newer of the two copies stays, they differ only in the name.
                if FileManager.default.fileExists(atPath: target.path) {
                    if Self.isNewer(target, than: url) {
                        try FileManager.default.removeItem(at: url)
                        return true
                    }
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.moveItem(at: url, to: target)
                return true
            } catch {
                Self.log.error("could not move a route removed by iCloud: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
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
        let restored = await Self.onIO { () -> [UUID] in
            let files = (try? FileManager.default.contentsOfDirectory(at: removed, includingPropertiesForKeys: nil)) ?? []
            var ids: [UUID] = []
            for url in files where url.pathExtension == "json" {
                let target = folder.appendingPathComponent(url.lastPathComponent)
                // In the list again meanwhile: the newer of the two copies stays.
                if FileManager.default.fileExists(atPath: target.path) {
                    if Self.isNewer(target, than: url) {
                        try? FileManager.default.removeItem(at: url)
                        continue
                    }
                    guard (try? FileManager.default.removeItem(at: target)) != nil else { continue }
                }
                guard (try? FileManager.default.moveItem(at: url, to: target)) != nil else { continue }
                if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) { ids.append(id) }
            }
            return ids
        }
        await reload()
        for id in restored { RouteSync.shared.localSave(id) }
    }

    private var removedFolder: URL { folder.appendingPathComponent("RemovedByICloud", isDirectory: true) }
    private var newerFolder: URL { folder.appendingPathComponent("FromNewerVersion", isDirectory: true) }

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
        guard let data = try? JSONEncoder().encode(route) else { return false }
        return write(data, to: url, in: folder)
    }

    nonisolated private static func write(_ data: Data, to url: URL, in folder: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log.error("write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Whether the first file holds a later change of the route; an unreadable one never counts as newer.
    nonisolated private static func isNewer(_ url: URL, than other: URL) -> Bool {
        guard let first = read(url) else { return false }
        guard let second = read(other) else { return true }
        return first.modified >= second.modified
    }

    /// Keeps the file under a new name that no later write can take.
    @discardableResult
    nonisolated private static func moveAside(_ url: URL, in folder: URL) -> Bool {
        let aside = folder.appendingPathComponent("Unreadable", isDirectory: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let target = aside.appendingPathComponent("\(stamp)-\(url.lastPathComponent)")
        do {
            try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: target)
            return true
        } catch {
            log.error("could not move an unreadable route aside: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
