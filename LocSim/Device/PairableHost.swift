import Darwin
import Foundation
import IDevice
import Network

/// Offers LocSim in Settings > Privacy & Security > Developer Mode as a host to pair with
/// (iOS 27). The user confirms with the device passcode and a 6-digit code; the result is a new
/// RPPairing file for this device. Nothing leaves the device.
///
/// Network.framework publishes the Bonjour service and takes the connection from Settings; idevice
/// needs a socket, so each connection is passed on to a listener on 127.0.0.1.
final class PairableHost: @unchecked Sendable {
    enum Event: Sendable {
        /// Settings can see LocSim now.
        case listed
        /// Settings connected; the code comes next.
        case connected
        /// The code to type into Settings.
        case code(String)
    }

    static let serviceType = "_remotepairing-pairable-host._tcp"

    /// Shown in Settings; idevice puts a computer model next to it, as iOS only lists computers.
    /// idevice derives the host identifier from the name but makes new keys on every run, and iOS
    /// keeps the first keys it saw for an identifier: with one fixed name, pairing again gave a
    /// file the device refused. So every run gets its own name.
    private static func newHostName() -> String {
        "LocSim " + String(format: "%04X", UInt16.random(in: .min ... .max))
    }

    private let queue = DispatchQueue(label: "com.rockykln.locsim.pairable-host")
    private let lock = NSLock()
    private var cancelled = false
    /// Why the listing stopped by itself, e.g. Local Network access is off.
    private var failure: DeviceError?
    private var listener: NWListener?
    private var relays: [Relay] = []
    private var loopbackFD: Int32 = -1

    /// Runs until the pairing finished, failed or `cancel()` was called. Blocks; call it off the
    /// main thread. `onEvent` is called on a background queue.
    func run(onEvent: @escaping @Sendable (Event) -> Void) throws -> Data {
        var handle: OpaquePointer?
        var serviceID: UnsafeMutablePointer<CChar>?
        var txtData: UnsafeMutablePointer<UInt8>?
        var txtLength: UInt = 0
        try Self.check(
            Self.newHostName().withCString { hostName in
                pairable_host_prepare(hostName, nil, false, &handle, &serviceID, &txtData, &txtLength, nil)
            }, "prepare")
        defer {
            pairable_host_free(handle)
            if let serviceID { idevice_string_free(serviceID) }
            if let txtData { idevice_data_free(txtData, txtLength) }
        }
        guard let handle, let serviceID, let txtData else {
            throw DeviceError(.other, "prepare: no host identity")
        }
        let name = String(cString: serviceID)
        let txt = try Self.txtRecord(Data(bytes: txtData, count: Int(txtLength)))

        let fd = try openLoopback()
        defer { closeLoopback() }
        let port = try Self.port(of: fd)
        try publish(name: name, txt: txt, relayTo: port, onListed: { onEvent(.listed) })
        defer { stopPublishing() }

        let client = try acceptOne(fd)
        defer { Darwin.close(client) }
        onEvent(.connected)

        let box = CodeBox(onEvent)
        let context = Unmanaged.passRetained(box)
        defer { context.release() }
        var peer: UnsafeMutablePointer<RpPairingPeerDeviceC>?
        var file: OpaquePointer?
        let result = pairable_host_accept_fd(handle, client, { code, context in
            guard let code, let context else { return }
            let box = Unmanaged<CodeBox>.fromOpaque(context).takeUnretainedValue()
            box.onEvent(.code(String(cString: code)))
        }, context.toOpaque(), &peer, &file)
        defer {
            rppairing_peer_device_free(peer)
            rp_pairing_file_free(file)
        }
        if isCancelled {
            if let result { idevice_error_free(result) }
            throw ended()
        }
        try Self.check(result, "pair")
        guard let file else { throw DeviceError(.other, "pair: no pairing file") }
        var bytes: UnsafeMutablePointer<UInt8>?
        var length: UInt = 0
        try Self.check(rp_pairing_file_to_bytes(file, &bytes, &length), "serialize")
        guard let bytes else { throw DeviceError(.other, "serialize: no data") }
        defer { idevice_data_free(bytes, length) }
        return Data(bytes: bytes, count: Int(length))
    }

    /// Stops listing LocSim in Settings and ends a pairing in progress.
    func cancel() {
        lock.withLock { cancelled = true }
        stopPublishing()
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func stop(_ error: DeviceError) {
        lock.withLock {
            if failure == nil { failure = error }
            cancelled = true
        }
        stopPublishing()
    }

    /// The reason the run ended without the user cancelling, if there is one.
    private func ended() -> Error {
        let failure: DeviceError? = lock.withLock { self.failure }
        if let failure { return failure }
        return CancellationError()
    }

    // MARK: Bonjour

    private func publish(name: String, txt: NWTXTRecord, relayTo port: UInt16, onListed: @escaping @Sendable () -> Void) throws {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw DeviceError(.localNetwork, "listener: \(error)")
        }
        listener.service = NWListener.Service(name: name, type: Self.serviceType, domain: "local", txtRecord: txt)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                onListed()
            case .waiting(let error), .failed(let error):
                // -65570: kDNSServiceErr_PolicyDenied, Local Network access is off for LocSim.
                if case .dns(let code) = error, code == -65570 {
                    self?.stop(DeviceError(.localNetwork, "listener: local network access denied"))
                } else if case .failed = state {
                    self?.stop(DeviceError(.other, "listener: \(error)"))
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.relay(connection, to: port)
        }
        lock.withLock {
            guard !cancelled else { return }
            self.listener = listener
            listener.start(queue: queue)
        }
        if isCancelled { throw ended() }
    }

    private func stopPublishing() {
        let (listener, relays) = lock.withLock {
            defer {
                self.listener = nil
                self.relays = []
            }
            return (self.listener, self.relays)
        }
        listener?.cancel()
        relays.forEach { $0.cancel() }
    }

    private func relay(_ inbound: NWConnection, to port: UInt16) {
        guard let port = NWEndpoint.Port(rawValue: port) else { inbound.cancel(); return }
        let outbound = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let relay = Relay(inbound, outbound, queue: queue)
        let accepted = lock.withLock {
            guard !cancelled else { return false }
            relays.append(relay)
            return true
        }
        guard accepted else { inbound.cancel(); return }
        relay.start()
    }

    /// TXT entries as idevice returns them: an XML plist dictionary.
    private static func txtRecord(_ data: Data) throws -> NWTXTRecord {
        guard let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw DeviceError(.other, "prepare: TXT data is not a dictionary")
        }
        var record = NWTXTRecord()
        for (key, value) in entries {
            switch value {
            case let text as String: _ = record.setEntry(.string(text), for: key)
            case let bytes as Data: _ = record.setEntry(.data(bytes), for: key)
            case let number as NSNumber: _ = record.setEntry(.string(number.stringValue), for: key)
            default: continue
            }
        }
        return record
    }

    // MARK: Loopback

    private func openLoopback() throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw DeviceError(.other, "socket: \(String(cString: strerror(errno)))") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(fd)
            throw DeviceError(.other, "loopback: \(reason)")
        }
        lock.withLock { loopbackFD = fd }
        return fd
    }

    private func closeLoopback() {
        let fd = lock.withLock {
            defer { loopbackFD = -1 }
            return loopbackFD
        }
        if fd >= 0 { Darwin.close(fd) }
    }

    private static func port(of fd: Int32) throws -> UInt16 {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { throw DeviceError(.other, "getsockname: \(String(cString: strerror(errno)))") }
        return UInt16(bigEndian: address.sin_port)
    }

    /// Waits for the relayed connection from Settings; polls so `cancel()` can end the wait.
    private func acceptOne(_ fd: Int32) throws -> Int32 {
        while !isCancelled {
            var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&entry, 1, 500)
            if ready < 0, errno != EINTR {
                throw DeviceError(.other, "poll: \(String(cString: strerror(errno)))")
            }
            guard ready > 0 else { continue }
            let client = accept(fd, nil, nil)
            if client >= 0 { return client }
            if errno != EINTR, errno != EAGAIN, errno != ECONNABORTED {
                throw DeviceError(.other, "accept: \(String(cString: strerror(errno)))")
            }
        }
        throw ended()
    }

    private static func check(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ step: String) throws {
        guard let err else { return }
        let message = err.pointee.message.map { String(cString: $0) } ?? "unknown error"
        let code = err.pointee.code
        let subCode = err.pointee.sub_code
        idevice_error_free(err)
        let codes = subCode != 0 ? "\(code)/\(subCode)" : "\(code)"
        throw DeviceError(.other, "\(step): \(message) (\(codes))", code: code, subCode: subCode)
    }
}

/// Passes the code from idevice's C callback on.
private final class CodeBox: @unchecked Sendable {
    let onEvent: @Sendable (PairableHost.Event) -> Void
    init(_ onEvent: @escaping @Sendable (PairableHost.Event) -> Void) { self.onEvent = onEvent }
}

/// Copies bytes both ways between the connection from Settings and the loopback listener.
private final class Relay: @unchecked Sendable {
    private let inbound: NWConnection
    private let outbound: NWConnection
    private let queue: DispatchQueue

    init(_ inbound: NWConnection, _ outbound: NWConnection, queue: DispatchQueue) {
        self.inbound = inbound
        self.outbound = outbound
        self.queue = queue
    }

    func start() {
        inbound.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.cancel()
            default: break
            }
        }
        outbound.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                pump(from: inbound, to: outbound)
                pump(from: outbound, to: inbound)
            case .failed, .cancelled:
                cancel()
            default:
                break
            }
        }
        inbound.start(queue: queue)
        outbound.start(queue: queue)
    }

    func cancel() {
        inbound.cancel()
        outbound.cancel()
    }

    private func pump(from source: NWConnection, to target: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            guard error == nil else { cancel(); return }
            guard let data, !data.isEmpty else {
                if complete { cancel() } else { pump(from: source, to: target) }
                return
            }
            target.send(content: data, completion: .contentProcessed { [weak self] sendError in
                guard let self else { return }
                if sendError != nil || complete { cancel() } else { pump(from: source, to: target) }
            })
        }
    }
}
