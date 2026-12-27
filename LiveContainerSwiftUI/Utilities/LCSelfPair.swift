//
//  LCSelfPair.swift
//  LiveContainerSwiftUI
//
//  On-device pairing for iOS 27: LiveContainer advertises itself as a pairable
//  host on `_remotepairing-pairable-host._tcp` (pinless) and the owner approves
//  "LiveContainer" in Settings › Privacy & Security › Developer Mode. The
//  RPPairing record iOS hands back is saved as LiveContainer's pairing file.
//
//  The same approach as Mobile Dive's SelfPair
//  (github.com/PallavAg/mobile-dive, Apache-2.0) and SideInstaller's siboot: a
//  background/continued task keeps the app alive while Settings is in front, the
//  socket only takes a connection from this phone itself, and the idevice
//  `pairable_host_*` functions (from the libidevice_ffi.a StikJIT is built
//  with, placed in Frameworks/idevice by Scripts/fetch-stikjit.sh) run the
//  pair-setup on the accepted socket. No PIN is shown: iOS 27 authorises a
//  same-device host in Settings.
//

import BackgroundTasks
import Darwin
import Foundation
import Network
import UIKit
#if canImport(idevice) && !targetEnvironment(simulator)
import idevice
#endif

@MainActor
final class LCSelfPair: NSObject, NetServiceDelegate {
    enum Failure: Error {
        case unavailable   // could not start / didn't finish
        case locked        // the phone locked before pairing ended
        case wiFi          // iOS only pairs over Wi-Fi
        case localNetwork  // Local Network access is off
        case timeout
        case declined      // iOS opened the connection but didn't confirm
        case cancelled
    }

    var onPublished: (@MainActor () -> Void)?
    /// Whether iOS runs the continued-processing task, the one whose progress
    /// the system shows in the Dynamic Island and on the Lock Screen. When it
    /// doesn't, `failure` says why and only the short background allowance is left.
    var onContinued: (@MainActor (_ running: Bool, _ failure: String?) -> Void)?
    private var completion: (@MainActor (Result<Data, Failure>) -> Void)?
    private var token: UUID?

    /// Call once while the app launches (from didFinishLaunching): BackgroundTasks
    /// wants every handler registered before launch finishes; asking on the first
    /// tap came back refused on iOS 27.
    static func registerAtLaunch() {
        if #available(iOS 26.0, *) {
            _ = LCPairingHold26.supportsContinuedProcessing
        }
    }
    private var timer: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant = .now
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var service: NetService?
    private var listener: DispatchSourceRead?
    private var connection: PairConnection?
    private let hold = LCPairingHold()

    func start(completion: @escaping @MainActor (Result<Data, Failure>) -> Void) {
        guard token == nil else { completion(.failure(.unavailable)); return }
        let app = UIApplication.shared
        guard app.applicationState == .active, app.isProtectedDataAvailable else {
            completion(.failure(.locked)); return
        }
        let id = UUID()
        token = id
        // iOS gives an app about half a minute in the background. Going to
        // Settings and finding Developer Mode often takes longer, so ask for the
        // continued processing task (it shows progress and the owner can stop it).
        hold.onChange = { [weak self] running, failure in self?.onContinued?(running, failure) }
        let extended = hold.begin { [weak self] in self?.finish(id, .failure(.timeout)) }
        deadline = .now + .seconds(LCPairingHold.limit)
        self.completion = completion
        NotificationCenter.default.addObserver(self, selector: #selector(locked),
            name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        background = app.beginBackgroundTask(withName: "Pair this iPhone") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Once iOS runs the continued task it keeps the app awake.
                if self.hold.running { self.release() }
                else { self.finish(id, .failure(.timeout)) }
            }
        }
        guard background != .invalid || extended else { finish(id, .failure(.timeout)); return }
        timer = Task { [self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            finish(id, .failure(.timeout))
        }
        Task { [weak self] in
            guard await LCSelfPair.onWiFi() else { self?.finish(id, .failure(.wiFi)); return }
            guard self?.token == id else { return }
            runPairWorker { [weak self] in
                let prepared = Result { try PairHost() }
                Task { @MainActor [weak self] in
                    guard let self, self.token == id else { return }
                    do { try self.advertise(prepared.get(), id: id) }
                    catch { self.finish(id, .failure((error as? Failure) ?? .unavailable)) }
                }
            }
        }
    }

    /// Settings only finds a pairing host over Wi-Fi. Say so before waiting.
    private static func onWiFi() async -> Bool {
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        defer { monitor.cancel() }
        let first = AsyncStream<Bool> { stream in
            monitor.pathUpdateHandler = { stream.yield($0.status == .satisfied); stream.finish() }
            monitor.start(queue: .global(qos: .userInitiated))
        }
        for await joined in first { return joined }
        return true
    }

    func cancel() {
        if let id = token { finish(id, .failure(.cancelled)) }
    }

    @objc private func locked() {
        if let id = token { finish(id, .failure(.locked)) }
    }

    // MARK: - Advertising and accepting

    private func advertise(_ host: PairHost, id: UUID) throws {
        guard ContinuousClock.now < deadline else { throw Failure.timeout }
        let (fd, port) = try LCSelfPair.listen()
        let incoming = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        listener = incoming
        incoming.setCancelHandler { Darwin.close(fd) }
        incoming.setEventHandler { [weak self] in
            guard let self, self.token == id, self.listener != nil, self.connection == nil else { return }
            guard ContinuousClock.now < self.deadline else {
                self.finish(id, .failure(.timeout))
                return
            }
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else {
                if errno != EAGAIN && errno != EINTR && errno != ECONNABORTED {
                    self.finish(id, .failure(.unavailable))
                }
                return
            }
            // Bonjour may be visible to peers on Wi-Fi. Reject remote endpoints
            // before passing the socket or any bytes to the pairing code.
            guard PhoneAddress.isLocal(client),
                  UIApplication.shared.isProtectedDataAvailable,
                  UIApplication.shared.applicationState != .active else {
                Darwin.close(client)
                return
            }
            let accepted = PairConnection(client)
            self.connection = accepted
            self.stopAdvertising()
            runPairWorker { [weak self] in
                let outcome: Result<Data, Failure> = Result { try host.pair(accepted) }
                    .mapError { $0 as? Failure ?? .declined }
                Task { @MainActor [weak self] in self?.finish(id, outcome) }
            }
        }
        incoming.resume()
        let publication = NetService(domain: "local.", type: "_remotepairing-pairable-host._tcp.",
                                     name: host.name, port: Int32(port))
        service = publication
        publication.delegate = self
        publication.includesPeerToPeer = false
        guard publication.setTXTRecord(host.txt) else { throw Failure.localNetwork }
        publication.publish(options: .noAutoRename)
    }

    nonisolated func netServiceDidPublish(_ sender: NetService) {
        Task { @MainActor [weak self] in
            guard let self, self.service === sender else { return }
            self.onPublished?()
        }
    }

    nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        Task { @MainActor [weak self] in
            guard let self, self.service === sender, let id = self.token else { return }
            self.finish(id, .failure(.localNetwork))
        }
    }

    private func stopAdvertising() {
        service?.delegate = nil
        service?.stop()
        service = nil
        listener?.cancel()
        listener = nil
    }

    private func finish(_ id: UUID, _ result: Result<Data, Failure>) {
        guard token == id else { return }
        token = nil
        let callback = completion
        completion = nil
        timer?.cancel()
        timer = nil
        NotificationCenter.default.removeObserver(self)
        stopAdvertising()
        connection?.interrupt()
        connection = nil
        // Save synchronously before releasing the limited background time.
        var outcome = result
        if !UIApplication.shared.isProtectedDataAvailable { outcome = .failure(.locked) }
        else if ContinuousClock.now >= deadline { outcome = .failure(.timeout) }
        callback?(outcome)
        if case .success = outcome { hold.end(paired: true) } else { hold.end(paired: false) }
        release()
    }

    private func release() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    private static func listen() throws -> (Int32, UInt16) {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw Failure.unavailable }
        var keep = false
        defer { if !keep { Darwin.close(fd) } }
        var dual: Int32 = 0
        var address = sockaddr_in6()
        var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
        address.sin6_len = UInt8(size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = in6addr_any
        guard Darwin.setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &dual, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              withUnsafeMutablePointer(to: &address, { p in
                  p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                      Darwin.bind(fd, $0, size) == 0 && Darwin.getsockname(fd, $0, &size) == 0
                  }
              }), address.sin6_port != 0, Darwin.listen(fd, 4) == 0 else { throw Failure.unavailable }
        keep = true
        return (fd, UInt16(bigEndian: address.sin6_port))
    }
}

// MARK: - Background time

/// Keeps pairing alive while the owner is in Settings, with the continued
/// processing task iOS 26 adds for work a person started (it shows progress
/// and a Stop button). If iOS declines it, the short background allowance of
/// `beginBackgroundTask` still applies and its expiry ends the attempt.
@MainActor
private final class LCPairingHold {
    static let limit = 240
    private var modern: AnyObject?
    var onChange: (@MainActor (Bool, String?) -> Void)?

    var running: Bool {
        if #available(iOS 26.0, *), let modern = modern as? LCPairingHold26 { return modern.running }
        return false
    }

    func begin(expired: @escaping () -> Void) -> Bool {
        if #available(iOS 26.0, *), LCPairingHold26.supportsContinuedProcessing {
            let hold = LCPairingHold26()
            hold.onChange = onChange
            modern = hold
            return hold.begin(expired: expired)
        }
        if #available(iOS 26.0, *) {
            onChange?(false, LCPairingHold26.failureReason)
        } else {
            onChange?(false, "BGTaskScheduler.register refused the identifier")
        }
        return false
    }

    func end(paired: Bool) {
        if #available(iOS 26.0, *), let modern = modern as? LCPairingHold26 {
            modern.end(paired: paired)
        }
        modern = nil
    }
}

@available(iOS 26.0, *)
@MainActor
private final class LCPairingHold26 {
    private static let fallbackIdentifier = "com.kdt.livecontainer.bgtask.pairing"
    /// The identifier submitted to BGTaskScheduler: an exact permitted identifier,
    /// or a concrete one under a registered wildcard.
    private static var submittedIdentifier = fallbackIdentifier
    private static var registrationAttempted = false
    private static var registered = false
    static var failureReason = "BGTaskScheduler.register refused the identifier"
    private static weak var current: LCPairingHold26?
    private var task: BGContinuedProcessingTask?
    private var expired: (() -> Void)?
    private var ticking: Task<Void, Never>?
    private var waiting = false
    var running: Bool { task != nil }
    var onChange: ((Bool, String?) -> Void)?

    static var supportsContinuedProcessing: Bool {
        registerIfNeeded()
        return registered
    }

    /// BackgroundTasks wants the launch handler registered before launch ends,
    /// and kills the app if the same identifier is registered twice. Try the
    /// exact identifier first (iOS 27 refuses wildcard registration), then a
    /// wildcard for systems that accept one.
    private static func registerIfNeeded() {
        guard !registrationAttempted else { return }
        registrationAttempted = true
        let bundleID = Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        let handler: @Sendable (BGTask) -> Void = { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask, let hold = Self.current, hold.waiting else {
                    task.setTaskCompleted(success: false)
                    return
                }
                hold.attach(task)
            }
        }
        var exact = [bundleID + ".bgtask.pairing"]
        if !exact.contains(fallbackIdentifier) {
            exact.append(fallbackIdentifier)
        }
        for id in permitted where !id.contains("*") && !exact.contains(id) && id.hasPrefix(bundleID + ".") {
            exact.append(id)
        }
        for id in exact where permitted.contains(id) {
            let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main, launchHandler: handler)
            NSLog("[LCSelfPair] BGTaskScheduler.register(%@) = %@", id, ok ? "YES" : "NO")
            if ok {
                submittedIdentifier = id
                registered = true
                return
            }
        }
        for entry in permitted where entry.hasSuffix(".*") {
            // The system accepts a wildcard registration on some versions; the
            // submitted request still needs a concrete identifier under it.
            let concrete = String(entry.dropLast()) + "pairing"
            let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: entry, using: .main, launchHandler: handler)
            NSLog("[LCSelfPair] BGTaskScheduler.register(%@) = %@ (wildcard for %@)", entry, ok ? "YES" : "NO", concrete)
            if ok {
                submittedIdentifier = concrete
                registered = true
                return
            }
        }
        failureReason = "BGTaskScheduler.register refused the identifier (bundle \(bundleID), plist: \(permitted.joined(separator: ", ")))"
        NSLog("[LCSelfPair] %@", failureReason)
    }

    func begin(expired: @escaping () -> Void) -> Bool {
        self.expired = expired
        Self.current = self
        waiting = true
        let request = BGContinuedProcessingTaskRequest(identifier: Self.submittedIdentifier,
            title: "Pair with LiveContainer",
            subtitle: "Settings › Privacy & Security › Developer Mode")
        request.strategy = .fail
        // If iOS declines, the short background allowance still applies and its
        // own expiration ends the attempt.
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            let failure = "\((error as NSError).domain) \((error as NSError).code)"
            onChange?(false, failure)
        }
        return true
    }

    private func attach(_ next: BGContinuedProcessingTask) {
        task = next
        onChange?(true, nil)
        next.progress.totalUnitCount = Int64(LCPairingHold.limit)
        next.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.waiting else { return }
                self.expired?()
            }
        }
        // The bar shows how much of the waiting time has passed.
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let task = self?.task, task.progress.completedUnitCount < Int64(LCPairingHold.limit - 1) else { return }
                task.progress.completedUnitCount += 1
            }
        }
    }

    func end(paired: Bool) {
        guard waiting else { return }
        waiting = false
        expired = nil
        ticking?.cancel()
        ticking = nil
        guard let task else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.submittedIdentifier)
            return
        }
        if paired { task.updateTitle("Paired", subtitle: "Return to LiveContainer") }
        task.progress.completedUnitCount = task.progress.totalUnitCount
        task.setTaskCompleted(success: paired)
        self.task = nil
    }
}

// MARK: - Sockets and workers

/// The SDK blocks on its own copy of the accepted fd. shutdown interrupts
/// both descriptors. The original stays owned until the worker returns.
private final class PairConnection: @unchecked Sendable {
    let fd: Int32
    init(_ fd: Int32) { self.fd = fd }
    func interrupt() { _ = Darwin.shutdown(fd, SHUT_RDWR) }
    deinit { Darwin.close(fd) }
}

private func runPairWorker(_ work: @escaping @Sendable () -> Void) {
    let thread = Thread(block: work)
    thread.name = "LiveContainer local pairing"
    thread.qualityOfService = .userInitiated
    thread.stackSize = 8 * 1024 * 1024
    thread.start()
}

private enum PhoneAddress {
    /// Both ends of the connection must be this phone's own addresses: the
    /// Bonjour advertisement is visible to other devices on the Wi-Fi.
    static func isLocal(_ fd: Int32) -> Bool {
        guard let peer = endpoint(fd, peer: true), let local = endpoint(fd, peer: false) else { return false }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return false }
        defer { freeifaddrs(first) }
        var addresses = Set<Data>()
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = item.pointee
            guard interface.ifa_flags & UInt32(IFF_UP) != 0,
                  let addr = interface.ifa_addr, let ip = canonical(UnsafePointer(addr)) else { continue }
            addresses.insert(ip)
        }
        return addresses.contains(peer) && addresses.contains(local)
    }

    private static func endpoint(_ fd: Int32, peer: Bool) -> Data? {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                let code = peer ? getpeername(fd, ptr, &length) : getsockname(fd, ptr, &length)
                return code == 0 ? canonical(UnsafePointer(ptr)) : nil
            }
        }
    }

    private static func canonical(_ address: UnsafePointer<sockaddr>) -> Data? {
        let size = Int(address.pointee.sa_len)
        switch Int32(address.pointee.sa_family) {
        case AF_INET where size >= MemoryLayout<sockaddr_in>.size:
            var v4 = UnsafeRawPointer(address).load(as: sockaddr_in.self).sin_addr
            return withUnsafeBytes(of: &v4) { Data($0) }
        case AF_INET6 where size >= MemoryLayout<sockaddr_in6>.size:
            var v6 = UnsafeRawPointer(address).load(as: sockaddr_in6.self).sin6_addr
            var bytes = withUnsafeBytes(of: &v6) { Data($0) }
            if bytes.prefix(12) == Data(repeating: 0, count: 10) + Data([0xff, 0xff]) { return Data(bytes.suffix(4)) }
            // Darwin sometimes embeds an interface index in link-local IPs.
            if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { bytes[2] = 0; bytes[3] = 0 }
            return bytes
        default: return nil
        }
    }
}

// MARK: - The idevice pairable host

#if canImport(idevice) && !targetEnvironment(simulator)

/// The identity is created once on a worker and is used by one connection.
/// Its lifetime extends through the blocking SDK call, even on cancellation.
private final class PairHost: @unchecked Sendable {
    private let handle: OpaquePointer
    let name: String
    let txt: Data

    init() throws {
        var host: OpaquePointer?
        var service: UnsafeMutablePointer<CChar>?
        var bytes: UnsafeMutablePointer<UInt8>?
        var count: UInt = 0
        defer {
            if let host { pairable_host_free(host) }
            if let service { idevice_string_free(service) }
            if let bytes { idevice_data_free(bytes, count) }
        }
        // iOS 27 Settings handles the owner's authorisation for this same-device
        // mode. Do not ask for a PIN or re-advertise the identity.
        if let e = pairable_host_prepare("LiveContainer", nil, true, &host, &service, &bytes, &count, nil) {
            idevice_error_free(e)
            throw LCSelfPair.Failure.unavailable
        }
        guard let identity = host, let service, let bytes, count > 0, count <= 16_384,
              let instance = String(validatingCString: service), !instance.isEmpty else {
            throw LCSelfPair.Failure.unavailable
        }
        let dict = try? PropertyListSerialization.propertyList(from: Data(bytes: bytes, count: Int(count)), format: nil)
        guard let fields = dict as? [String: String], !fields.isEmpty else { throw LCSelfPair.Failure.unavailable }
        txt = NetService.data(fromTXTRecord: fields.mapValues { Data($0.utf8) })
        name = instance
        handle = identity
        host = nil
    }
    deinit { pairable_host_free(handle) }

    func pair(_ peer: PairConnection) throws -> Data {
        var result: OpaquePointer?
        var bytes: UnsafeMutablePointer<UInt8>?
        var count: UInt = 0
        defer {
            if let bytes { Self.erase(bytes, count) }
            if let result { rp_pairing_file_free(result) }
        }
        if let e = pairable_host_accept_fd(handle, peer.fd, nil, nil, nil, &result) {
            idevice_error_free(e)
            throw LCSelfPair.Failure.declined
        }
        guard let result else { throw LCSelfPair.Failure.declined }
        if let e = rp_pairing_file_to_bytes(result, &bytes, &count) {
            idevice_error_free(e)
            throw LCSelfPair.Failure.declined
        }
        guard let record = bytes, count > 0, count < 65_536 else { throw LCSelfPair.Failure.declined }
        // Transfer ownership of the serialized record instead of creating a
        // second heap copy. Also wipe failed, late or cancelled results.
        bytes = nil
        return Data(bytesNoCopy: record, count: Int(count), deallocator: .custom { address, length in
            Self.erase(address.assumingMemoryBound(to: UInt8.self), UInt(length))
        })
    }

    private static func erase(_ pointer: UnsafeMutablePointer<UInt8>, _ count: UInt) {
        _ = memset_s(pointer, Int(count), 0, Int(count))
        idevice_data_free(pointer, count)
    }
}

#else

/// Simulator builds (and builds without the idevice module) have no pairing host.
private final class PairHost {
    init() throws { throw LCSelfPair.Failure.unavailable }
    let name = ""
    let txt = Data()
    func pair(_ peer: PairConnection) throws -> Data { throw LCSelfPair.Failure.unavailable }
}

#endif
