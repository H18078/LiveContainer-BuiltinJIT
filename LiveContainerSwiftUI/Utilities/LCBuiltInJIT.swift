// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Built-in StikJIT: the Settings-side glue.
//
// The helper (LCJITHelper.appex) attaches a debugger through StikJIT, which
// reaches this iPhone's own Remote Pairing service through the VPN's local
// loopback (10.7.0.1:49152 by default). It needs a pairing file: the one imported
// here (StikDebug's, or one made with idevice_pair) is kept in LiveContainer's
// own container at LCJITPairingPath() and handed to the helper with each
// request.
//
// The script for an app: its own jitLaunchScriptJs (base64, the .js picked in
// the app's settings) as "js:<base64>"; else the default picked in Settings >
// JIT, "universal" (StikJIT's universal.js, brk #0xf00d) or "legacy" (legacy.js,
// brk #0x69, for the apps that use the legacy breakpoint).

import Foundation
import Darwin
import Network
import UIKit

enum LCBuiltInJIT {
    /// Set in Settings before LiveContainer restarts into the guest; read and
    /// cleared by LiveContainerMain (LCBootstrap.m) just before invokeAppMain.
    static let pendingKey = "LCBuiltInJIT"
    /// When the pending launch was requested, so an interrupted relaunch cannot
    /// trigger JIT on a later, unrelated launch.
    static let askedAtKey = "LCBuiltInJITAskedAt"
    /// The script for the next classic launch ("universal", "legacy", "js:<base64>").
    static let scriptKey = "LCBuiltInJITScript"
    /// Settings > JIT: the default script for apps without one of their own, in
    /// the app group defaults: "auto" (the default when nothing is stored: read
    /// the app's code, see detectedScriptKind), "universal" or "legacy".
    static let scriptKindKey = "LCBuiltInJITScriptKind"
    /// Multitask: the app group defaults LiveProcess.appex waits on (LCBootstrap.m)
    /// and that LiveContainer (the UI) clears when the helper failed to start.
    static let sharedPendingKey = "LCBuiltInJITShared"
    static let sharedScriptKey = "LCBuiltInJITSharedScript"
    /// Optional: the Remote Pairing port, when 49152 isn't it. The helper sends
    /// it to StikJIT; unset, StikJIT looks for the port itself.
    static let portKey = "LCBuiltInJITPort"
    /// The Remote Pairing port found on this boot, kept so the next launch can
    /// hand it to the helper without running Bonjour discovery again. Cleared
    /// when the boot changes (the listener may get another port after a restart).
    private static let resolvedPortKey = "LCBuiltInJITResolvedPort"
    private static let resolvedPortBootKey = "LCBuiltInJITResolvedPortBoot"
    /// Boot on which the developer disk image was seen usable; the helper skips
    /// its probe + image-mounter check while this matches the current boot.
    private static let devicePreparedBootKey = "LCBuiltInJITDDIReadyBoot"
    /// Optional: the address the VPN's local loopback carries back to this
    /// iPhone. Empty or unset (or not an IPv4 address): 10.7.0.1.
    static let deviceIPKey = "LCBuiltInJITDeviceIP"
    /// What the helper said last (written by LCJITHelperLauncher.m).
    static let lastResultKey = "LCBuiltInJITLastResult"

    /// The loopback address: what the VPN carries back to this iPhone. 10.7.0.1
    /// unless set in Settings (the default of Loopback.conf and LocalDevVPN).
    static var deviceIP: String { configuredDeviceIP ?? "10.7.0.1" }

    /// The loopback address typed in Settings, or nil when none is (or it
    /// isn't an IPv4 address).
    static var configuredDeviceIP: String? {
        let stored = (UserDefaults.standard.string(forKey: deviceIPKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var address = in_addr()
        guard !stored.isEmpty, inet_pton(AF_INET, stored, &address) == 1 else { return nil }
        return stored
    }

    /// Stores the loopback address from Settings (empty clears it). A change
    /// forgets the resolved port: the next probe resolves it again.
    static func setDeviceIP(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != (UserDefaults.standard.string(forKey: deviceIPKey) ?? "") else { return }
        UserDefaults.standard.set(trimmed, forKey: deviceIPKey)
        forgetResolvedPort()
    }

    /// The port may differ on another network; resolve it again.
    private static func forgetResolvedPort() {
        portCacheLock.lock()
        cachedPort = nil
        portCacheLock.unlock()
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: resolvedPortKey)
        defaults.removeObject(forKey: resolvedPortBootKey)
    }

    private static let bootID: String? = {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.size
        var mib = [CTL_KERN, KERN_BOOTTIME]
        let result = mib.withUnsafeMutableBufferPointer { buffer in
            sysctl(buffer.baseAddress!, 2, &bootTime, &size, nil, 0)
        }
        guard result == 0 else { return nil }
        return "\(bootTime.tv_sec)"
    }()

    private static func persistedResolvedPort() -> UInt16? {
        let defaults = UserDefaults.standard
        guard let savedBoot = defaults.string(forKey: resolvedPortBootKey) else { return nil }
        guard let bootID, savedBoot == bootID else {
            // A new boot: the Remote Pairing listener may be on another port.
            defaults.removeObject(forKey: resolvedPortKey)
            defaults.removeObject(forKey: resolvedPortBootKey)
            return nil
        }
        let stored = defaults.integer(forKey: resolvedPortKey)
        guard stored > 0, stored <= 65535 else { return nil }
        return UInt16(stored)
    }

    /// The developer disk image answers on this boot: let the next helper
    /// request skip StikJIT's endpoint probe and DDI-mount check.
    static func markDevicePrepared() {
        guard let bootID else { return }
        UserDefaults.standard.set(bootID, forKey: devicePreparedBootKey)
    }

    /// The image is not mounted (or its state is unknown now): prepare fully.
    static func clearDevicePrepared() {
        UserDefaults.standard.removeObject(forKey: devicePreparedBootKey)
    }

    /// The Remote Pairing port picked in Settings, nil for Auto.
    static var configuredPort: UInt16? {
        guard let port = UserDefaults.standard.object(forKey: portKey) as? Int,
              port > 0, port <= 65535 else { return nil }
        return UInt16(port)
    }

    /// Stores the port from Settings: empty, zero or out of range clears it
    /// (Auto). A change forgets the resolved port.
    static func setConfiguredPort(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let port: Int? = {
            guard let value = Int(trimmed), value > 0, value <= 65535 else { return nil }
            return value
        }()
        guard port != (UserDefaults.standard.object(forKey: portKey) as? Int) else { return }
        forgetResolvedPort()
        guard let port else {
            UserDefaults.standard.removeObject(forKey: portKey)
            return
        }
        UserDefaults.standard.set(port, forKey: portKey)
    }

    static var pairingPath: String { LCJITPairingPath() }

    static var pairingData: Data? {
        guard let data = FileManager.default.contents(atPath: pairingPath), !data.isEmpty else { return nil }
        return data
    }

    static var hasPairing: Bool { pairingData != nil }

    /// Whether LiveContainer itself is signed with get-task-allow, the
    /// entitlement a debugger needs to attach to a process: StikJIT's guide
    /// asks the host to check it before starting the helper.
    static var hostHasGetTaskAllow: Bool { LCJITHostHasGetTaskAllow() }

    static func importPairing(from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        try savePairing(data)
    }

    /// Writes a pairing record to LCJITPairingPath(): imported from a file, or
    /// made by the on-device pairing (LCSelfPair).
    static func savePairing(_ data: Data) throws {
        guard !data.isEmpty else {
            throw NSError(domain: "LCBuiltInJIT", code: 1, userInfo: [NSLocalizedDescriptionKey: "That file is empty."])
        }
        var destination = URL(fileURLWithPath: pairingPath)
        let fileManager = FileManager.default
        var directory = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try data.write(to: destination, options: [.atomic, .completeFileProtection])
        try destination.setResourceValues(values)
    }

    static func removePairing() {
        try? FileManager.default.removeItem(atPath: pairingPath)
    }

    enum Tunnel: Equatable {
        case up
        case down
        /// iOS refused the connection: Local Network access is off for LiveContainer.
        case localNetworkDenied
        /// The loopback address doesn't go through a VPN tunnel on this iPhone.
        case notThroughTunnel
        /// On mobile data without Wi-Fi, iOS keeps the Remote Pairing listener
        /// closed: nothing answers through the tunnel until Airplane Mode is on.
        case listenerClosedOnMobileData
    }

    /// Whether the VPN's local loopback answers: a TCP connection to this
    /// iPhone's Remote Pairing service at the loopback address (10.7.0.1 by
    /// default) and port (from Settings, the Bonjour advert, or 49152). Only
    /// this iPhone answers there.
    static func probeTunnel(timeout: TimeInterval = 2.5) async -> Tunnel {
        let address = deviceIP
        guard routesThroughTunnel(address) else { return .notThroughTunnel }
        let started = Date()
        if let configured = configuredPort {
            return await probe(address: address, port: configured, timeout: timeout)
        }
        if let cached = cachedResolvedPort {
            // A cached port should answer at once on loopback. Give it only a
            // short try so a restarted listener (new port) falls through to a
            // fresh lookup instead of eating the whole timeout.
            let cachedResult = await probe(address: address, port: cached, timeout: min(timeout, 0.75))
            if cachedResult == .up { return .up }
            if cachedResult == .localNetworkDenied || cachedResult == .listenerClosedOnMobileData {
                return cachedResult
            }
            forgetResolvedPort()
        }
        let lookupBudget = timeout - Date().timeIntervalSince(started)
        guard lookupBudget > 0.1 else { return .down }
        let port = await resolvedPort(timeout: min(2, lookupBudget))
        let probeBudget = timeout - Date().timeIntervalSince(started)
        guard probeBudget > 0.05 else { return .down }
        let result = await probe(address: address, port: port, timeout: probeBudget)
        if result == .up {
            // Also remember the 49152 fallback once it answers: otherwise every
            // launch pays the Bonjour timeout again when no advert is found.
            _ = storeResolvedPort(port)
        }
        return result
    }

    private static func probe(address: String, port: UInt16, timeout: TimeInterval) async -> Tunnel {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return .down }
        let connection = NWConnection(host: NWEndpoint.Host(address), port: endpointPort, using: .tcp)
        let queue = DispatchQueue(label: "com.kdt.livecontainer.jit.tunnel-probe")
        return await withCheckedContinuation { continuation in
            final class Once: @unchecked Sendable { var answered = false }
            let once = Once()
            let answer: @Sendable (Tunnel) -> Void = { tunnel in
                guard !once.answered else { return }
                once.answered = true
                connection.cancel()
                continuation.resume(returning: tunnel)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    answer(.up)
                case .waiting, .failed:
                    if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                        answer(.localNetworkDenied)
                    } else if onMobileDataOnly() {
                        answer(.listenerClosedOnMobileData)
                    } else {
                        answer(.down)
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                answer(onMobileDataOnly() ? .listenerClosedOnMobileData : .down)
            }
        }
    }

    /// The text for a probe that didn't come up: one message per cause. Empty
    /// for `.up`.
    static func tunnelFailureMessage(_ tunnel: Tunnel) -> String {
        switch tunnel {
        case .up: return ""
        case .localNetworkDenied: return "lc.jit.builtin.localNetworkMsg".loc
        case .listenerClosedOnMobileData: return "lc.jit.builtin.mobileDataMsg".loc
        case .notThroughTunnel: return "lc.jit.builtin.addressNotTunnel %@".localizeWithFormat(deviceIP)
        case .down: return "lc.jit.builtin.vpnOffMsg %@".localizeWithFormat(endpointDescription)
        }
    }

    // MARK: - Loopback endpoint (address and port)

    /// "address:port" as the probe would dial it, for messages.
    static var endpointDescription: String {
        "\(deviceIP):\(configuredPort ?? cachedResolvedPort ?? 49152)"
    }

    private static let portCacheLock = NSLock()
    private static var cachedPort: UInt16?

    /// The port the probe resolved this boot, if it did. Kept in memory for
    /// this process and in standard defaults for the next launch into the guest.
    static var cachedResolvedPort: UInt16? {
        portCacheLock.lock(); defer { portCacheLock.unlock() }
        if let cachedPort { return cachedPort }
        guard let stored = persistedResolvedPort() else { return nil }
        cachedPort = stored
        return stored
    }

    /// The Remote Pairing port: the one set in Settings; else the one this
    /// iPhone advertises on `_remotepairing._tcp` (its loopback one first),
    /// remembered for this boot: the listener keeps its port until the iPhone
    /// restarts; else 49152. The fallback is stored once a probe confirms it
    /// answers (see probeTunnel).
    static func resolvedPort(timeout: TimeInterval = 2) async -> UInt16 {
        if let configured = configuredPort { return configured }
        if let cached = cachedResolvedPort { return cached }
        let discovered: UInt16? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: RemotePairingPortResolver.resolve(timeout: timeout))
            }
        }
        guard let discovered else { return 49152 }
        return storeResolvedPort(discovered)
    }

    /// Caches the resolved port (the first one wins: the listener keeps its
    /// port until the iPhone restarts). Synchronous, so it can take the lock
    /// from `resolvedPort`'s async context.
    private static func storeResolvedPort(_ port: UInt16) -> UInt16 {
        portCacheLock.lock()
        if cachedPort == nil { cachedPort = port }
        let resolved = cachedPort ?? port
        portCacheLock.unlock()
        if let bootID {
            let defaults = UserDefaults.standard
            defaults.set(Int(resolved), forKey: resolvedPortKey)
            defaults.set(bootID, forKey: resolvedPortBootKey)
        }
        return resolved
    }

    /// Asks the helper to ready the device (reach it through the tunnel, mount
    /// Apple's developer disk image). Blocking: call off the main thread.
    static func prepareBlocking(timeout: TimeInterval) -> (ok: Bool, summary: String, log: [String]) {
        guard let pairing = pairingData else {
            return (false, "lc.jit.builtin.importFirst".loc, [])
        }
        var request: [AnyHashable: Any] = ["op": "prepare", "pairing": pairing]
        request["deviceIP"] = deviceIP
        if let port = configuredPort ?? cachedResolvedPort { request["port"] = Int(port) }
        var error: NSError?
        guard let reply = LCJITHelperRun(request, timeout, &error) else {
            return (false, error?.localizedDescription ?? "The JIT helper did not answer.", [])
        }
        let ok = (reply["ok"] as? Bool) ?? false
        let summary = (reply["summary"] as? String) ?? ""
        let log = (reply["log"] as? [String]) ?? []
        if ok { markDevicePrepared() }
        return (ok, summary, log)
    }

    /// What the helper reports for Settings > JIT (op "status"): whether the
    /// device has TXM/SPTM (nil when it can't tell), whether it already has a
    /// developer disk image mounted (nil without a pairing file or when the
    /// tunnel doesn't answer) and what the disk image cache holds.
    struct HelperStatus {
        let txmPresent: Bool?
        let ddiMounted: Bool?
        let ddiFiles: Int
        let ddiBytes: Int64
    }

    /// Asks the helper for its status. Blocking: call off the main thread.
    static func helperStatusBlocking(timeout: TimeInterval = 20) -> HelperStatus? {
        var request: [AnyHashable: Any] = ["op": "status"]
        // With the pairing file the helper can also ask the iPhone whether it
        // already has a developer disk image; a quick tunnel check comes first.
        if let pairing = pairingData { request["pairing"] = pairing }
        request["deviceIP"] = deviceIP
        if let port = configuredPort ?? cachedResolvedPort { request["port"] = Int(port) }
        var error: NSError?
        guard let reply = LCJITHelperRun(request, timeout, &error) else { return nil }
        let txm = reply["txm"] as? Bool
        let mounted = reply["ddiMounted"] as? Bool
        if mounted == true {
            markDevicePrepared()
        } else if mounted == false {
            clearDevicePrepared()
        }
        let files = (reply["ddiFiles"] as? NSNumber)?.intValue ?? 0
        let bytes = (reply["ddiBytes"] as? NSNumber)?.int64Value ?? 0
        return HelperStatus(txmPresent: txm, ddiMounted: mounted, ddiFiles: files, ddiBytes: bytes)
    }

    /// Asks the helper to forget the cached developer disk image files
    /// (StikJIT.resetCachedDDI); the next preparation downloads them again.
    /// Blocking: call off the main thread.
    static func resetDDICacheBlocking(timeout: TimeInterval = 30) -> (ok: Bool, summary: String) {
        var error: NSError?
        guard let reply = LCJITHelperRun(["op": "resetddi"], timeout, &error) else {
            return (false, error?.localizedDescription ?? "The JIT helper did not answer.")
        }
        let ok = (reply["ok"] as? Bool) ?? false
        return (ok, (reply["summary"] as? String) ?? "")
    }

    /// The arm64 `brk #imm16` instructions of the two bundled scripts
    /// (0xD4200000 | imm16 << 5), little endian as they sit in the binary:
    /// `brk #0xf00d` and `brk #0x69`.
    private static let universalBreakpoint: [UInt8] = [0xA0, 0x01, 0x3E, 0xD4]
    private static let legacyBreakpoint: [UInt8] = [0x20, 0x0D, 0x20, 0xD4]

    /// Which bundled script a guest app expects, read from its code: an app
    /// with `brk #0xf00d` (its `brk #0x69` probe does not count) wants
    /// universal.js; one that only has `brk #0x69` wants legacy.js. The main
    /// executable first, then the dylibs and frameworks beside it. nil when
    /// neither instruction is there.
    ///
    /// The result is cached per bundle against its files' sizes and
    /// modification dates: apps are large and the scan runs on every launch.
    static func detectedScriptKind(appBundlePath: String?) -> String? {
        guard let bundlePath = appBundlePath else { return nil }
        let bundle = URL(fileURLWithPath: bundlePath)
        let files = scriptScanFiles(in: bundle)
        let fingerprint = scriptScanFingerprint(files)
        let kindKey = "LCBuiltInJITDetectedScriptKind." + bundlePath
        let fingerprintKey = "LCBuiltInJITDetectedScriptFingerprint." + bundlePath
        let defaults = UserDefaults.standard
        if defaults.string(forKey: fingerprintKey) == fingerprint,
           let cached = defaults.string(forKey: kindKey) {
            return cached == "none" ? nil : cached
        }

        let universal = Data(universalBreakpoint)
        let legacy = Data(legacyBreakpoint)
        var sawLegacy = false
        var detected: String?
        for (index, url) in files.enumerated() {
            guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { continue }
            if data.range(of: universal) != nil {
                detected = "universal"
                break
            }
            if data.range(of: legacy) != nil {
                // The main executable decides on its own: its `brk #0x69`
                // means legacy, whatever an embedded framework holds.
                if index == 0 {
                    detected = "legacy"
                    break
                }
                sawLegacy = true
            }
        }
        if detected == nil, sawLegacy { detected = "legacy" }
        defaults.set(detected ?? "none", forKey: kindKey)
        defaults.set(fingerprint, forKey: fingerprintKey)
        return detected
    }

    private static func scriptScanFiles(in bundle: URL) -> [URL] {
        let fm = FileManager.default
        var files: [URL] = []
        if let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")),
           let executable = info["CFBundleExecutable"] as? String {
            files.append(bundle.appendingPathComponent(executable))
        }
        if let frameworks = try? fm.contentsOfDirectory(at: bundle.appendingPathComponent("Frameworks"), includingPropertiesForKeys: nil) {
            for item in frameworks {
                if item.pathExtension == "framework" {
                    files.append(item.appendingPathComponent(item.deletingPathExtension().lastPathComponent))
                } else if item.pathExtension == "dylib" {
                    files.append(item)
                }
            }
        }
        return files
    }

    private static func scriptScanFingerprint(_ files: [URL]) -> String {
        var parts: [String] = []
        for url in files {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? -1
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? -1
            parts.append("\(url.path)|\(size)|\(mtime)")
        }
        return parts.sorted().joined(separator: "\n")
    }

    /// The "script" string the helper takes: the app's own script (base64 of
    /// its text, as jitLaunchScriptJs keeps it) when there is one; else the
    /// default picked in Settings > JIT -- "auto" (nothing stored): the app's
    /// code decides (detectedScriptKind, universal when it can't tell), or
    /// "universal" / "legacy" as the user forced.
    static func scriptPayload(perAppBase64: String?, appBundlePath: String? = nil) -> String {
        if let base64 = perAppBase64, !base64.isEmpty { return "js:" + base64 }
        let kind = LCUtils.appGroupUserDefault.string(forKey: scriptKindKey) ?? "auto"
        switch kind {
        case "universal": return "universal"
        case "legacy": return "legacy"
        default: return detectedScriptKind(appBundlePath: appBundlePath) ?? "universal"
        }
    }

    /// `scriptPayload`, off the main thread: on a cache miss it maps and scans
    /// the app's executable and frameworks.
    static func scriptPayloadAsync(perAppBase64: String?, appBundlePath: String? = nil) async -> String {
        await Task.detached(priority: .userInitiated) {
            LCBuiltInJIT.scriptPayload(perAppBase64: perAppBase64, appBundlePath: appBundlePath)
        }.value
    }

    /// Multitask: the guest runs in LiveProcess.appex. Checks what the helper
    /// needs, then sets the app group flags LiveProcess waits on (LCBootstrap.m)
    /// while LiveContainer (this process) starts the helper to attach to its
    /// pid (`jitLaunch(withPID:)`). Throws a String (Error) on what's missing.
    static func prepareMultitask(script: String?, appBundlePath: String? = nil) async throws {
        guard hostHasGetTaskAllow else {
            throw "lc.jit.builtin.noGetTaskAllow".loc
        }
        guard hasPairing else {
            throw "lc.jit.builtin.needPairing".loc
        }
        let tunnel = await probeTunnel()
        guard tunnel == .up else {
            throw tunnelFailureMessage(tunnel)
        }
        let payload = await scriptPayloadAsync(perAppBase64: script, appBundlePath: appBundlePath)
        let defaults = LCUtils.appGroupUserDefault
        defaults.set(payload, forKey: sharedScriptKey)
        defaults.set(true, forKey: sharedPendingKey)
        // A copy in this process's own defaults as well: AppSceneViewController
        // hands it to LiveProcess in the extension request, so the wait works
        // even if the app group isn't shared by the signing.
        UserDefaults.standard.set(payload, forKey: sharedScriptKey)
        UserDefaults.standard.set(true, forKey: sharedPendingKey)
    }

    /// LiveProcess is no longer waited for: the helper failed to start.
    static func cancelMultitask() {
        let defaults = LCUtils.appGroupUserDefault
        defaults.removeObject(forKey: sharedPendingKey)
        defaults.removeObject(forKey: sharedScriptKey)
        UserDefaults.standard.removeObject(forKey: sharedPendingKey)
        UserDefaults.standard.removeObject(forKey: sharedScriptKey)
    }

    // MARK: - Network facts (loopback route, mobile data, internet)

    private struct InterfaceAddress {
        let name: String
        let family: Int32
        let address: String
    }

    /// This iPhone's IPv4/IPv6 interface addresses (numeric), from getifaddrs.
    private static func interfaceAddresses() -> [InterfaceAddress] {
        var result: [InterfaceAddress] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(first) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            pointer = current.pointee.ifa_next
            guard let addr = current.pointee.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let name = String(cString: current.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = family == AF_INET
                ? socklen_t(MemoryLayout<sockaddr_in>.size)
                : socklen_t(MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(addr, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            result.append(InterfaceAddress(name: name, family: family, address: String(cString: host)))
        }
        return result
    }

    /// A Wi-Fi interface: en0, or another en* (some iPhones put Wi-Fi on en2).
    private static func isWiFiInterface(_ name: String) -> Bool {
        guard name.hasPrefix("en"), name.count > 2,
              name.dropFirst(2).allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return true
    }

    /// A tunnel interface: what a VPN brings up (the loopback's utun included).
    private static func isTunnelInterface(_ name: String) -> Bool {
        name.hasPrefix("utun") || name.hasPrefix("ipsec")
            || name.hasPrefix("tap") || name.hasPrefix("ppp")
    }

    /// The interface the route to `ip` leaves by. A UDP socket is connected to
    /// a discard port and never sends a packet: the kernel picks the source
    /// address in connect(), and getsockname() returns it.
    static func routeInterface(to ip: String) -> String? {
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = in_port_t(UInt16(9).bigEndian)
        guard ip.withCString({ inet_pton(AF_INET, $0, &remote.sin_addr) }) == 1 else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let dialled = withUnsafePointer(to: remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard dialled == 0 else { return nil }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0, local.sin_addr.s_addr != 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var address = local.sin_addr
        guard inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        let source = String(cString: buffer)
        return interfaceAddresses().first { $0.family == AF_INET && $0.address == source }?.name
    }

    /// Whether `ip` routes through a tunnel interface: the VPN's local loopback.
    static func routesThroughTunnel(_ ip: String) -> Bool {
        guard let name = routeInterface(to: ip) else { return false }
        return isTunnelInterface(name)
    }

    /// The tunnel interface `ip` routes through (e.g. "utun6"); nil when it
    /// doesn't go through a tunnel.
    static func tunnelInterfaceName(for ip: String) -> String? {
        guard let name = routeInterface(to: ip), isTunnelInterface(name) else { return nil }
        return name
    }

    /// On mobile data and not on Wi-Fi. iOS keeps this iPhone's Remote Pairing
    /// listener closed then, so nothing answers through the loopback on any
    /// port until Airplane Mode is on (StikJIT's INTEGRATION.md, step 6).
    static func onMobileDataOnly() -> Bool {
        var cellular = false
        var wifi = false
        for iface in interfaceAddresses() {
            if iface.name.hasPrefix("pdp_ip") {
                if iface.family == AF_INET6 && iface.address.lowercased().hasPrefix("fe80") { continue }
                cellular = true
            } else if isWiFiInterface(iface.name) {
                if iface.family == AF_INET && !iface.address.hasPrefix("169.254.") { wifi = true }
                if iface.family == AF_INET6 && !iface.address.lowercased().hasPrefix("fe80") { wifi = true }
            }
        }
        return cellular && !wifi
    }

    /// Whether this iPhone has a network path (Wi-Fi or cellular): false in
    /// Airplane Mode. Prepare JIT needs one to download the developer disk
    /// image when the iPhone doesn't have it yet.
    static func hasInternet(timeout: TimeInterval = 1.5) async -> Bool {
        final class Once: @unchecked Sendable { var answered = false }
        let once = Once()
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "com.kdt.livecontainer.jit.internet-check")
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let answer: @Sendable (Bool) -> Void = { online in
                guard !once.answered else { return }
                once.answered = true
                monitor.cancel()
                continuation.resume(returning: online)
            }
            monitor.pathUpdateHandler = { path in
                switch path.status {
                case .satisfied: answer(true)
                case .unsatisfied: answer(false)
                default: break
                }
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                answer(monitor.currentPath.status == .satisfied)
            }
        }
    }
}

/// Finds the port this iPhone's Remote Pairing listener is on: the
/// `_remotepairing._tcp` service it advertises on the local network, the one
/// on the loopback interface when there is one. Nil when no advert answered in
/// time (the caller falls back to 49152, the port iOS usually hands out
/// first). Same approach as StikJIT's resolver.
private final class RemotePairingPortResolver {
    private let queue = DispatchQueue(label: "com.kdt.livecontainer.jit.port-resolver")
    private let completion = DispatchSemaphore(value: 0)
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var selectedService: NWEndpoint?
    private var selectedLoopback = false
    private var resolvedPort: UInt16?
    private var finished = false

    static func resolve(timeout: TimeInterval) -> UInt16? {
        let worker = RemotePairingPortResolver()
        worker.queue.async { worker.start() }
        _ = worker.completion.wait(timeout: .now() + max(timeout, 0.1))
        return worker.queue.sync {
            worker.finish()
            return worker.resolvedPort
        }
    }

    private func start() {
        guard !finished else { return }
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: parameters)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.finished else { return }
            let candidates = results.compactMap { result -> (endpoint: NWEndpoint, isLoopback: Bool)? in
                guard case .service = result.endpoint else { return nil }
                return (result.endpoint, result.interfaces.contains { $0.name.hasPrefix("lo") })
            }
            guard let selected = candidates.first(where: { $0.isLoopback }) ?? candidates.first,
                  self.selectedService == nil || (!self.selectedLoopback && selected.isLoopback) else { return }
            self.selectedService = selected.endpoint
            self.selectedLoopback = selected.isLoopback
            self.connection?.cancel()
            let connection = NWConnection(to: selected.endpoint, using: parameters)
            self.connection = connection
            connection.pathUpdateHandler = { [weak self, weak connection] path in
                guard let self, let connection, self.connection === connection, !self.finished else { return }
                if path.status == .satisfied { self.recordPort(from: connection) }
            }
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection, self.connection === connection, !self.finished else { return }
                switch state {
                case .ready, .waiting:
                    self.recordPort(from: connection)
                case .failed:
                    self.finish()
                default:
                    break
                }
            }
            connection.start(queue: self.queue)
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.finish() }
        }
        browser.start(queue: queue)
    }

    private func recordPort(from connection: NWConnection) {
        guard case .hostPort(_, let port) = connection.currentPath?.remoteEndpoint,
              port.rawValue != 0 else { return }
        resolvedPort = port.rawValue
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        browser?.cancel()
        connection?.cancel()
        completion.signal()
    }
}
