import CloudKit
import Foundation
import LocSimCore
import os

/// Opt-in, with the same switch as favorites: saved routes on every device of the Apple Account,
/// through CloudKit in the person's private database. LocSim runs no server and cannot read it.
/// Each route is one record; its file goes as an asset, its name and date as encrypted fields.
///
/// No route is ever lost through a sync:
/// - A route deleted on another device is moved aside here, see `RouteStore.removedByICloud`.
/// - Signing out, switching accounts or deleting LocSim's data in iCloud keeps the routes here.
/// - When two devices changed the same route, the newer change wins; only a name can change.
@MainActor
final class RouteSync: CKSyncEngineDelegate {
    static let shared = RouteSync()

    private static let containerID = "iCloud.com.rockykln.locsim"

    /// Whether iCloud can be used: signed in, and iCloud on for LocSim. nil while unknown.
    static func accountAvailable() async -> Bool? {
        switch try? await CKContainer(identifier: containerID).accountStatus() {
        case .available: return true
        case .noAccount, .restricted: return false
        default: return nil
        }
    }
    private static let zoneID = CKRecordZone.ID(zoneName: "Routes")
    private static let recordType = "Route"
    private static let log = Logger(subsystem: "com.rockykln.locsim", category: "iCloud")

    private var engine: CKSyncEngine?
    private var known = Known()

    /// What this device knows about iCloud, kept between launches.
    private struct Known: Codable {
        /// Whether the zone was created; after it was deleted, it is created again with the next change.
        var zoneSaved = false
        /// The system fields of each record, so a change replaces it instead of conflicting.
        var records: [String: Data] = [:]
        /// Not sent for a reason the engine does not retry, such as a full iCloud: sent again when
        /// LocSim comes to the front.
        var retry: Set<String> = []

        init() {}

        // Fields added later are missing in older files.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            zoneSaved = try c.decodeIfPresent(Bool.self, forKey: .zoneSaved) ?? false
            records = try c.decodeIfPresent([String: Data].self, forKey: .records) ?? [:]
            retry = try c.decodeIfPresent(Set<String>.self, forKey: .retry) ?? []
        }
    }

    private let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("RouteSync", isDirectory: true)
    private var stateFile: URL { folder.appendingPathComponent("state.json") }
    private var knownFile: URL { folder.appendingPathComponent("known.plist") }
    /// Copies of route files while they upload; a rename meanwhile must not change one.
    private var uploads: URL { folder.appendingPathComponent("Uploads", isDirectory: true) }

    private init() {}

    static var isOn: Bool { FavoriteSync.isOn }

    /// Once the routes are loaded at launch.
    func start() {
        guard Self.isOn, engine == nil else { return }
        connect(fresh: false)
    }

    /// Turned on in Settings: this device's routes go up, the others come down; nothing is removed.
    func turnedOn() {
        guard Self.isOn else { return }
        engine = nil
        reset()
        connect(fresh: true)
    }

    /// Turned off: this device keeps its routes, iCloud keeps them for the other devices.
    func turnedOff() {
        engine = nil
        reset()
    }

    /// LocSim came to the front. Without push notifications this is when changes from other devices arrive.
    func becameActive() {
        guard let engine else { return }
        if !known.retry.isEmpty {
            engine.state.add(pendingRecordZoneChanges: known.retry.map {
                CKSyncEngine.PendingRecordZoneChange.saveRecord(CKRecord.ID(recordName: $0, zoneID: Self.zoneID))
            })
            known.retry = []
            saveKnown()
        }
        Task {
            do {
                try await engine.fetchChanges()
            } catch {
                Self.log.error("fetch failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func localSave(_ id: UUID) {
        guard let engine else { return }
        if !known.zoneSaved { engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))]) }
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(Self.recordID(id))])
    }

    func localDelete(_ id: UUID) {
        guard let engine else { return }
        engine.state.add(pendingRecordZoneChanges: [.deleteRecord(Self.recordID(id))])
    }

    private func connect(fresh: Bool) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Nothing uploads before the engine runs; copies left from an earlier run are of no use.
        try? FileManager.default.removeItem(at: uploads)
        let state = fresh ? nil : loadState()
        if !fresh { known = loadKnown() }
        let database = CKContainer(identifier: Self.containerID).privateCloudDatabase
        let engine = CKSyncEngine(CKSyncEngine.Configuration(database: database, stateSerialization: state, delegate: self))
        self.engine = engine
        // Without a saved state this device has not synced yet: all of its routes go up.
        if state == nil { sendAll() }
    }

    private func reset() {
        known = Known()
        try? FileManager.default.removeItem(at: folder)
    }

    private func sendAll() {
        guard let engine else { return }
        engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
        let store = RouteStore.shared
        if store.isLoaded {
            engine.state.add(pendingRecordZoneChanges: store.items.map { .saveRecord(Self.recordID($0.id)) })
            return
        }
        // Turned on right after launch: the list is not read yet and would send nothing.
        Task {
            await store.waitUntilLoaded()
            guard engine === self.engine else { return }
            engine.state.add(pendingRecordZoneChanges: store.items.map { .saveRecord(Self.recordID($0.id)) })
        }
    }

    private static func recordID(_ id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: id.uuidString, zoneID: zoneID)
    }

    // MARK: - Engine

    nonisolated func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await handle(event, syncEngine)
    }

    nonisolated func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard !pending.isEmpty else { return nil }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { recordID in
            // nil when the route is gone meanwhile: the engine then drops the change.
            await self.record(for: recordID)
        }
    }

    private func handle(_ event: CKSyncEngine.Event, _ syncEngine: CKSyncEngine) async {
        // An engine replaced by turning the switch off and on again may still report.
        guard syncEngine === engine else { return }
        switch event {
        case .stateUpdate(let update):
            saveState(update.stateSerialization)
        case .accountChange(let change):
            switch change.changeType {
            case .signIn, .switchAccounts:
                // The routes here join those of the account; none are removed.
                known = Known()
                saveKnown()
                sendAll()
            case .signOut:
                known = Known()
                saveKnown()
            @unknown default:
                break
            }
        case .fetchedDatabaseChanges(let changes):
            for deletion in changes.deletions where deletion.zoneID == Self.zoneID {
                known = Known()
                saveKnown()
                // Keys reset with Advanced Data Protection: the data is gone, the routes here go up again.
                // Deleted in Settings: the routes stay here and go up again with the next change.
                if deletion.reason == .encryptedDataReset { sendAll() }
                Self.log.notice("route zone removed in iCloud")
            }
        case .fetchedRecordZoneChanges(let changes):
            for modification in changes.modifications {
                await apply(modification.record)
            }
            for deletion in changes.deletions where deletion.recordID.zoneID == Self.zoneID {
                known.records[deletion.recordID.recordName] = nil
                if let id = UUID(uuidString: deletion.recordID.recordName) {
                    await RouteStore.shared.removeByICloud(id)
                }
            }
            saveKnown()
        case .sentDatabaseChanges(let changes):
            if changes.savedZones.contains(where: { $0.zoneID == Self.zoneID }) {
                known.zoneSaved = true
                saveKnown()
            }
            for failure in changes.failedZoneSaves {
                Self.log.error("zone not saved: \(failure.error.localizedDescription, privacy: .public)")
            }
        case .sentRecordZoneChanges(let changes):
            for record in changes.savedRecords {
                remember(record)
                removeUpload(record.recordID)
            }
            for failure in changes.failedRecordSaves {
                removeUpload(failure.record.recordID)
                await failed(failure.record.recordID, failure.error, syncEngine)
            }
            for recordID in changes.deletedRecordIDs {
                known.records[recordID.recordName] = nil
                if let id = UUID(uuidString: recordID.recordName) { RouteStore.shared.deletionSent(id) }
            }
            for (recordID, error) in changes.failedRecordDeletes {
                if error.code == .unknownItem {
                    known.records[recordID.recordName] = nil
                    if let id = UUID(uuidString: recordID.recordName) { RouteStore.shared.deletionSent(id) }
                } else {
                    Self.log.error("route not deleted in iCloud: \(error.localizedDescription, privacy: .public)")
                }
            }
            saveKnown()
        case .willFetchChanges, .willFetchRecordZoneChanges, .didFetchRecordZoneChanges, .didFetchChanges,
             .willSendChanges, .didSendChanges:
            break
        @unknown default:
            break
        }
    }

    private func failed(_ recordID: CKRecord.ID, _ error: CKError, _ syncEngine: CKSyncEngine) async {
        switch error.code {
        case .serverRecordChanged:
            // Changed on another device too: the newer one wins.
            guard let server = error.serverRecord else { break }
            if let format = server["format"] as? Int, format > SavedRoute.format {
                // Stored by a later version: kept aside here, never written over from here.
                await apply(server)
                break
            }
            remember(server)
            let serverModified: Date? = server.encryptedValues["modified"]
            let localModified = UUID(uuidString: recordID.recordName)
                .flatMap { id in RouteStore.shared.items.first { $0.id == id }?.modified }
            if let localModified, localModified > serverModified ?? .distantPast {
                syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
            } else {
                await apply(server)
            }
        case .zoneNotFound:
            known.zoneSaved = false
            known.records[recordID.recordName] = nil
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
            syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
        case .unknownItem:
            // Gone in iCloud while this device still knew it: sent again as a new record.
            known.records[recordID.recordName] = nil
            syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .requestRateLimited,
             .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled:
            // The engine tries these again itself.
            break
        case .quotaExceeded, .assetFileNotFound, .assetFileModified:
            known.retry.insert(recordID.recordName)
            Self.log.error("route not saved in iCloud, tried again later: \(error.localizedDescription, privacy: .public)")
        default:
            Self.log.error("route not saved in iCloud: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Records

    private func record(for recordID: CKRecord.ID) async -> CKRecord? {
        guard let id = UUID(uuidString: recordID.recordName) else { return nil }
        // A later version stored it in a format this one cannot read: this one must not write over it.
        if await RouteStore.shared.isFromNewerVersion(id) { return nil }
        // The file as stored, so fields of a later version stay.
        guard let stored = await RouteStore.shared.stored(id) else { return nil }
        let route = stored.route
        let data = stored.data
        let format = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["format"] as? Int ?? 1
        let copy = uploads.appendingPathComponent("\(recordID.recordName).json")
        do {
            try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
            try data.write(to: copy, options: .atomic)
        } catch {
            Self.log.error("upload copy failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let record = knownRecord(recordID) ?? CKRecord(recordType: Self.recordType, recordID: recordID)
        record.encryptedValues["name"] = route.name
        record.encryptedValues["modified"] = route.modified
        // Plain, so a version that cannot read the file still knows not to write over it.
        record["format"] = format
        record["file"] = CKAsset(fileURL: copy)
        return record
    }

    private func apply(_ record: CKRecord) async {
        guard record.recordType == Self.recordType, record.recordID.zoneID == Self.zoneID,
              let id = UUID(uuidString: record.recordID.recordName) else { return }
        // Deleted here and not yet in iCloud, also after a restart: it stays deleted, the deletion goes up.
        if engine?.state.pendingRecordZoneChanges.contains(.deleteRecord(record.recordID)) == true { return }
        guard let url = (record["file"] as? CKAsset)?.fileURL, let data = try? Data(contentsOf: url) else {
            Self.log.error("route from iCloud without a readable file")
            return
        }
        // Not remembered unless it was read: a change from here then meets a conflict instead of
        // replacing a version this one did not take in.
        let route: SavedRoute
        do {
            route = try JSONDecoder().decode(SavedRoute.self, from: data)
        } catch let newer as SavedRoute.NewerFormat {
            await RouteStore.shared.keepFromNewerVersion(id, data: data)
            Self.log.notice("route from a later version (format \(newer.format, privacy: .public)) kept aside")
            return
        } catch {
            // Damaged: the route here, if any, stays as it is.
            Self.log.error("route from iCloud could not be read")
            return
        }
        guard route.id == id else { return }
        switch await RouteStore.shared.applyFromICloud(route, data: data) {
        case .written:
            remember(record)
        case .keptLocal:
            // The one here is newer: it goes up instead.
            remember(record)
            engine?.state.add(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
        case .deletedHere:
            // A save here would replace the pending deletion, and the route would stay in iCloud.
            break
        case .failed:
            break
        }
    }

    private func remember(_ record: CKRecord) {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        known.records[record.recordID.recordName] = coder.encodedData
    }

    private func knownRecord(_ recordID: CKRecord.ID) -> CKRecord? {
        guard let data = known.records[recordID.recordName],
              let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

    private func removeUpload(_ recordID: CKRecord.ID) {
        try? FileManager.default.removeItem(at: uploads.appendingPathComponent("\(recordID.recordName).json"))
    }

    // MARK: - Stored state

    private func loadState() -> CKSyncEngine.State.Serialization? {
        guard let data = try? Data(contentsOf: stateFile) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    private func saveState(_ state: CKSyncEngine.State.Serialization) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
        } catch {
            Self.log.error("sync state not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func loadKnown() -> Known {
        guard let data = try? Data(contentsOf: knownFile),
              let stored = try? PropertyListDecoder().decode(Known.self, from: data) else { return Known() }
        return stored
    }

    private func saveKnown() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try PropertyListEncoder().encode(known).write(to: knownFile, options: .atomic)
        } catch {
            Self.log.error("sync records not saved: \(error.localizedDescription, privacy: .public)")
        }
    }
}
