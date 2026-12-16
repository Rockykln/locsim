import CryptoKit
import Foundation
import LocSimCore

extension DDIMethod {
    static var current: DDIMethod {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return method(major: v.majorVersion, minor: v.minorVersion)
    }
}

/// Downloads the DDI from doronz88/DeveloperDiskImage, pinned to a commit and
/// verified against known hashes.
enum DDIStore {
    private static let commit = "d2d3e18b695e0e0bec3051f13e7ca6e0a50241e9"
    /// GitHub first. Where it is blocked, as often in China, jsDelivr serves the same commit.
    /// Every file is checked against its hash, whichever source it came from.
    private static let allSources: [URL] = [
        "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/\(commit)/PersonalizedImages",
        "https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@\(commit)/PersonalizedImages",
        "https://fastly.jsdelivr.net/gh/doronz88/DeveloperDiskImage@\(commit)/PersonalizedImages",
        "https://gcore.jsdelivr.net/gh/doronz88/DeveloperDiskImage@\(commit)/PersonalizedImages",
    ].map { URL(string: $0)! }

    private static var sources: [URL] {
        #if DEBUG
        // Launch with -ddiWithoutGitHub YES to try the mirrors as where GitHub is blocked.
        if UserDefaults.standard.bool(forKey: "ddiWithoutGitHub") { return Array(allSources.dropFirst()) }
        #endif
        return allSources
    }

    /// Downloaded and imported images.
    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DDI", isDirectory: true)
    }

    static func directory(for method: DDIMethod) -> URL {
        root.appendingPathComponent("\(commit.prefix(10))-\(method.rawValue)", isDirectory: true)
    }

    static func isDownloaded(_ method: DDIMethod) -> Bool {
        let dir = directory(for: method)
        return method.files.allSatisfy { size(of: dir.appendingPathComponent($0.name)) > 0 }
    }

    @MainActor private static var running: [DDIMethod: Task<URL, Error>] = [:]

    /// Concurrent callers (a connect and the Settings button) share one download per method,
    /// so they never remove or move the same files under each other.
    @MainActor
    static func prepare(_ method: DDIMethod, log: @escaping (String) -> Void) async throws -> URL {
        if let task = running[method] { return try await task.value }
        let task = Task { @MainActor in try await download(method, log: log) }
        running[method] = task
        defer { running[method] = nil }
        return try await task.value
    }

    @MainActor
    private static func download(_ method: DDIMethod, log: (String) -> Void) async throws -> URL {
        let dir = directory(for: method)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            // About 16 MB that can be downloaded again; keep it out of backups.
            var root = dir.deletingLastPathComponent()
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? root.setResourceValues(values)
        } catch {
            throw DeviceError(DeviceError.isOutOfSpace(error) ? .storage : .ddiDownload,
                              "Cannot create DDI folder: \(error.localizedDescription)")
        }

        // Images for another method (an iOS update switched it) or an older commit are not used
        // again. Removed first, so a download that fails for lack of space does not keep them too.
        removeOthers(than: [dir, importedDirectory(method)])

        // The source that worked last is tried first for the next file.
        var order = sources
        for file in method.files {
            let target = dir.appendingPathComponent(file.name)
            if await verify(target, file.sha256) { continue }
            try? fm.removeItem(at: target)

            var fetched: URL?
            var failures: [String] = []
            for source in order {
                let host = source.host ?? "?"
                log("downloading \(file.name) from \(host)")
                do {
                    let (downloaded, response) = try await session.download(
                        from: source.appendingPathComponent("\(method.folder)/\(file.name)"))
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if status == 200, await verify(downloaded, file.sha256) {
                        fetched = downloaded
                        order.removeAll { $0 == source }
                        order.insert(source, at: 0)
                        break
                    }
                    try? fm.removeItem(at: downloaded)
                    failures.append(status == 200 ? "\(host) does not match" : "\(host) HTTP \(status)")
                } catch let error where DeviceError.isOutOfSpace(error) {
                    // A full device is no network problem, and another source does not help.
                    throw DeviceError(.storage, "Cannot download \(file.name): \(error.localizedDescription)")
                } catch {
                    if Task.isCancelled { throw error }
                    failures.append("\(host) \(error.localizedDescription)")
                }
            }
            guard let temp = fetched else {
                throw DeviceError(.ddiDownload, "DDI download failed or does not match: \(file.name), "
                                  + failures.joined(separator: "; "))
            }
            do {
                try fm.moveItem(at: temp, to: target)
            } catch {
                try? fm.removeItem(at: temp)
                if await verify(target, file.sha256) { continue }
                throw DeviceError(DeviceError.isOutOfSpace(error) ? .storage : .ddiDownload,
                                  "Cannot store \(file.name): \(error.localizedDescription)")
            }
        }
        return dir
    }

    private static func removeOthers(than kept: [URL]) {
        let fm = FileManager.default
        let names = Set(kept.map(\.lastPathComponent))
        for other in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where !names.contains(other.lastPathComponent) {
            try? fm.removeItem(at: other)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }()

    /// Any images on the device, also for another method than the current one.
    static var hasFiles: Bool {
        // An empty folder left by a failed first download does not count.
        guard let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return false
        }
        return items.contains { item in
            ((item as? URL).flatMap { try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile }) == true
        }
    }

    static func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    // Hashing the image (about 16 MB) off the main actor keeps the UI responsive.
    private static func verify(_ url: URL, _ sha256: String) async -> Bool {
        await Task.detached(priority: .utility) { Self.matches(url, sha256) }.value
    }

    private static func matches(_ url: URL, _ sha256: String) -> Bool {
        guard size(of: url) > 0, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return digest == sha256
    }

    static func size(of url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
}
