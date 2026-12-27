// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Settings > JIT > Built-in StikJIT: the pairing file, the VPN's local
// loopback, Apple's developer disk image and the default JIT script, one
// section each, with a status icon like the rest of iOS Settings.

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LCBuiltInJITSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    /// "auto" (nothing stored): the app's own code decides (universal or legacy).
    @AppStorage("LCBuiltInJITScriptKind", store: LCUtils.appGroupUserDefault) private var scriptKind = "auto"

    @State private var pairingImported = false
    @State private var importing = false
    @State private var confirmRemove = false
    /// On-device pairing (iOS 27): the host advertised until the owner
    /// approves LiveContainer in Settings › Developer Mode.
    @State private var selfPairing = false
    @State private var selfPairNote = ""
    /// What iOS said about the continued-processing task (its progress card is
    /// the one in the Dynamic Island); empty until it answered.
    @State private var selfPairHold = ""
    @State private var selfPair: LCSelfPair?

    @State private var tunnel: LCBuiltInJIT.Tunnel? = nil
    @State private var checkingTunnel = false

    @State private var preparing = false
    /// nil until the helper answered this launch: not prepared yet.
    @State private var prepared: Bool? = nil
    @State private var preparedText = ""

    /// From the helper's "status" op: TXM/SPTM and whether the iPhone already
    /// has a developer disk image (nil = unknown when answered, before the
    /// first answer statusLoaded is false), and the disk image cache.
    @State private var statusLoaded = false
    @State private var statusFailed = false
    @State private var statusRefreshID: UUID? = nil
    @State private var txmPresent: Bool? = nil
    @State private var ddiMounted: Bool? = nil
    @State private var ddiFiles = 0
    @State private var ddiBytes: Int64 = 0
    @State private var resetting = false

    @State private var errorMessage = ""
    @State private var errorShown = false

    /// What LiveContainer's last classic launch with the built-in enabler logged
    /// (LCBootstrap.m: the low hole and the debugger), shown at the bottom.
    @State private var launchDiag: [String] = []

    var body: some View {
            LCPage(spacing: LCTheme.s6) {
                LCSection(title: "lc.jit.builtin.pairing".loc, footer: pairingFooterText) {
                    LCRowGroup {
                        statusRow(ok: pairingImported, title: "lc.jit.builtin.pairing".loc,
                                  value: pairingImported ? "lc.jit.builtin.imported".loc : "lc.jit.builtin.notImported".loc)
                        LCDivider(leadingInset: LCTheme.cardPadding)
                        Button {
                            importing = true
                        } label: {
                            LCRow(
                                title: pairingImported ? "lc.jit.builtin.replacePairing".loc : "lc.jit.builtin.importPairing".loc,
                                systemImage: "doc.badge.plus"
                            )
                        }
                        .buttonStyle(.plain)
                        if #available(iOS 27.0, *) {
                            LCDivider(leadingInset: LCTheme.cardPadding)
                            Button {
                                pairThisPhone()
                            } label: {
                                LCRow(
                                    title: selfPairing ? "lc.jit.builtin.selfPairCancel".loc : "lc.jit.builtin.selfPair".loc,
                                    subtitle: selfPairing ? nil : "lc.jit.builtin.selfPairSubtitle".loc,
                                    systemImage: "iphone.gen3.radiowaves.left.and.right"
                                ) {
                                    if selfPairing { ProgressView() }
                                }
                            }
                            .buttonStyle(.plain)
                            if selfPairing {
                                LCDivider(leadingInset: LCTheme.cardPadding)
                                Button {
                                    openDeveloperModeSettings()
                                } label: {
                                    LCRow(
                                        title: "lc.jit.builtin.openSettings".loc,
                                        subtitle: "lc.jit.builtin.openSettingsSubtitle".loc,
                                        systemImage: "gearshape"
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        if pairingImported {
                            LCDivider(leadingInset: LCTheme.cardPadding)
                            Button(role: .destructive) {
                                confirmRemove = true
                            } label: {
                                LCRow(title: "lc.jit.builtin.removePairing".loc, systemImage: "trash", iconTint: LCTheme.destructive)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                LCSection(title: "lc.jit.builtin.vpn".loc, footer: "lc.jit.builtin.vpnFooter".loc) {
                    LCRowGroup {
                        statusRow(ok: tunnelStatus.ok, unknown: tunnelStatus.unknown,
                                  title: "lc.jit.builtin.status".loc, value: tunnelStatus.text)
                        LCDivider(leadingInset: LCTheme.cardPadding)
                        Button {
                            Task { await checkTunnel() }
                        } label: {
                            LCRow(title: "lc.jit.builtin.checkConnection".loc, systemImage: "arrow.clockwise") {
                                if checkingTunnel { ProgressView() }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(checkingTunnel)
                    }
                }

                LCSection(title: "lc.jit.builtin.ddi".loc, footer: ddiFooterText) {
                    LCRowGroup {
                        statusRow(ok: txmPresent == true, unknown: txmPresent != true,
                                  title: "lc.jit.builtin.txm".loc, value: txmText)
                        LCDivider(leadingInset: LCTheme.cardPadding)
                        statusRow(ok: ddiMounted == true, unknown: ddiMounted != true,
                                  title: "lc.jit.builtin.ddi".loc, value: ddiStateText)
                        LCDivider(leadingInset: LCTheme.cardPadding)
                        statusRow(ok: ddiFiles > 0 || cacheNotNeeded, unknown: ddiFiles == 0 && !cacheNotNeeded,
                                  title: "lc.jit.builtin.ddiCache".loc,
                                  value: cacheNotNeeded ? "lc.jit.builtin.cacheNotNeeded".loc : cacheText)
                        LCDivider(leadingInset: LCTheme.cardPadding)
                        Button {
                            prepare()
                        } label: {
                            LCRow(
                                title: prepareTitle,
                                systemImage: isReady ? "checkmark.circle" : "bolt.fill"
                            ) {
                                if preparing { ProgressView() }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(preparing || resetting || !pairingImported)
                        LCDivider(leadingInset: LCTheme.cardPadding)
                        Button {
                            resetDDI()
                        } label: {
                            LCRow(title: "lc.jit.builtin.resetDDI".loc, systemImage: "arrow.counterclockwise", iconTint: LCTheme.secondaryLabel) {
                                if resetting { ProgressView() }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(preparing || resetting || ddiFiles == 0)
                    }
                }

                LCSection(title: "lc.jit.builtin.script".loc, footer: "lc.jit.builtin.scriptFooter".loc) {
                    SelectMenu(
                        "lc.jit.builtin.defaultScript".loc,
                        selection: $scriptKind,
                        options: ["auto", "universal", "legacy"],
                        label: { kind in
                            switch kind {
                            case "universal": return "lc.jit.builtin.scriptUniversal".loc
                            case "legacy": return "lc.jit.builtin.scriptLegacy".loc
                            default: return "lc.jit.builtin.scriptAuto".loc
                            }
                        }
                    )
                    .zIndex(2)
                }
                .zIndex(2)

                if !launchDiag.isEmpty {
                    LCSection(title: "lc.jit.builtin.lastLaunch".loc, footer: "lc.jit.builtin.lastLaunchFooter".loc) {
                        LCCard {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(launchDiag.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.footnote.monospaced())
                                        .foregroundStyle(LCTheme.secondaryLabel)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("lc.jit.builtin.title".loc)
            .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            pairingImported = LCBuiltInJIT.hasPairing
            launchDiag = (UserDefaults.standard.array(forKey: "LCBuiltInJITDiag") as? [String]) ?? []
        }
        .onDisappear {
            statusRefreshID = nil
        }
        .task {
            await checkTunnel()
            refreshStatus()
        }
        // Back from the VPN app or Airplane Mode: ask again by itself.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await checkTunnel() }
            refreshStatus()
        }
        .betterFileImporter(isPresented: $importing, types: [.data], multiple: false, callback: { fileUrls in
            guard let url = fileUrls.first else { return }
            do {
                try LCBuiltInJIT.importPairing(from: url)
                pairingImported = true
                // A different pairing file: whatever was prepared for the old
                // one no longer counts.
                prepared = nil
                preparedText = ""
            } catch {
                showError(error.localizedDescription)
            }
        }, onDismiss: {
            importing = false
        })
        .confirmationDialog("lc.jit.builtin.removeTitle".loc, isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("lc.jit.builtin.removePairing".loc, role: .destructive) {
                LCBuiltInJIT.removePairing()
                pairingImported = false
                prepared = nil
                preparedText = ""
            }
            Button("lc.common.cancel".loc, role: .cancel) {}
        } message: {
            Text("lc.jit.builtin.removeMsg".loc)
        }
        .alert("lc.common.error".loc, isPresented: $errorShown) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }

    // MARK: - Rows

    private func statusRow(ok: Bool, unknown: Bool = false, title: String, value: String) -> some View {
        LCRow(title: title) {
            HStack(spacing: LCTheme.s2) {
                Text(value)
                    .font(.subheadline)
                    .foregroundStyle(LCTheme.secondaryLabel)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Image(systemName: unknown ? "circle" : (ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                    .foregroundStyle(unknown ? LCTheme.tertiaryLabel : (ok ? LCTheme.success : LCTheme.warning))
                    .accessibilityHidden(true)
            }
        }
    }

    /// While the on-device pairing runs, its note and what iOS said about the
    /// continued-processing task stand in for the footer.
    private var pairingFooterText: String {
        guard selfPairing else { return "lc.jit.builtin.pairingFooter".loc }
        return [selfPairNote, selfPairHold].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private var tunnelStatus: (ok: Bool, unknown: Bool, text: String) {
        if checkingTunnel && tunnel == nil { return (false, true, "lc.jit.builtin.checking".loc) }
        if let tunnel = tunnel {
            switch tunnel {
            case .up: return (true, false, "lc.jit.builtin.connected".loc)
            case .localNetworkDenied: return (false, false, "lc.jit.builtin.localNetworkOff".loc)
            case .listenerClosedOnMobileData: return (false, false, "lc.jit.builtin.mobileDataState".loc)
            case .notThroughTunnel: return (false, false, "lc.jit.builtin.notThroughVPN".loc)
            case .down: return (false, false, "lc.jit.builtin.notConnected".loc)
            }
        }
        return (false, true, "lc.jit.builtin.notChecked".loc)
    }

    private var ddiStateText: String {
        if preparing { return "lc.jit.builtin.preparing".loc }
        guard statusLoaded else { return "lc.jit.builtin.checking".loc }
        guard let ddiMounted else { return "lc.jit.builtin.unknown".loc }
        return ddiMounted ? "lc.jit.builtin.mounted".loc : "lc.jit.builtin.notMounted".loc
    }

    private var cacheSizeText: String {
        ByteCountFormatter.string(fromByteCount: ddiBytes, countStyle: .file)
    }

    private var ddiFooterText: String {
        if prepared == true && !preparedText.isEmpty {
            return "lc.jit.builtin.ddiReady %@".localizeWithFormat(preparedText)
        }
        if ddiFiles > 0 {
            return "lc.jit.builtin.cacheFooter %@".localizeWithFormat(cacheSizeText)
        }
        if ddiMounted == true {
            return "lc.jit.builtin.ddiMountedFooter".loc
        }
        return "lc.jit.builtin.ddiFooter".loc
    }

    private var txmText: String {
        guard statusLoaded else { return "lc.jit.builtin.checking".loc }
        guard let txmPresent else { return "lc.jit.builtin.txmUnknown".loc }
        return txmPresent ? "lc.jit.builtin.txmPresent".loc : "lc.jit.builtin.txmNotPresent".loc
    }

    private var cacheText: String {
        guard statusLoaded else { return "lc.jit.builtin.checking".loc }
        if statusFailed { return "lc.jit.builtin.unknown".loc }
        guard ddiFiles > 0 else { return "lc.jit.builtin.cacheNone".loc }
        return "lc.jit.builtin.cacheValue %@".localizeWithFormat(cacheSizeText)
    }

    /// The iPhone already has the disk image mounted: nothing to cache.
    private var cacheNotNeeded: Bool { statusLoaded && !statusFailed && ddiMounted == true && ddiFiles == 0 }

    /// The developer disk image is mounted (or was prepared this launch):
    /// JIT is ready, whichever of the two said so.
    private var isReady: Bool { prepared == true || (statusLoaded && ddiMounted == true) }

    private var prepareTitle: String {
        if preparing { return "lc.jit.builtin.preparing".loc }
        if isReady { return "lc.jit.builtin.recheck".loc }
        return "lc.jit.builtin.prepare".loc
    }

    // MARK: - Actions

    @MainActor
    private func checkTunnel() async {
        if checkingTunnel { return }
        checkingTunnel = true
        tunnel = await LCBuiltInJIT.probeTunnel()
        checkingTunnel = false
    }

    /// The helper's "status": TXM/SPTM and the developer disk image cache.
    @MainActor
    private func refreshStatus() {
        let requestID = UUID()
        statusRefreshID = requestID
        // The helper call blocks (it waits for the app extension), so it runs
        // off the main actor.
        Task.detached(priority: .userInitiated) {
            let status = LCBuiltInJIT.helperStatusBlocking()
            await MainActor.run {
                guard statusRefreshID == requestID else { return }
                statusLoaded = true
                guard let status else {
                    statusFailed = true
                    txmPresent = nil
                    ddiMounted = nil
                    ddiFiles = 0
                    ddiBytes = 0
                    return
                }
                statusFailed = false
                txmPresent = status.txmPresent
                ddiMounted = status.ddiMounted
                ddiFiles = status.ddiFiles
                ddiBytes = status.ddiBytes
            }
        }
    }

    private func resetDDI() {
        guard !resetting, !preparing else { return }
        resetting = true
        Task.detached(priority: .userInitiated) {
            let result = LCBuiltInJIT.resetDDICacheBlocking()
            await MainActor.run {
                resetting = false
                if result.ok {
                    prepared = nil
                    preparedText = ""
                    refreshStatus()
                } else {
                    showError(result.summary.isEmpty ? "lc.jit.builtin.resetDDI".loc : result.summary)
                }
            }
        }
    }

    private func prepare() {
        guard !preparing, pairingImported else { return }
        guard LCBuiltInJIT.hostHasGetTaskAllow else {
            showError("lc.jit.builtin.noGetTaskAllow".loc)
            return
        }
        // The iPhone already has the disk image mounted: nothing is downloaded,
        // so it also works offline (Airplane Mode with the loopback on). Without
        // it, the download needs a network path.
        let mountedAlready = (ddiMounted == true)
        preparing = true
        preparedText = ""
        Task.detached(priority: .userInitiated) {
            if !mountedAlready {
                let online = await LCBuiltInJIT.hasInternet()
                if !online {
                    await MainActor.run {
                        preparing = false
                        showError("lc.jit.builtin.needInternet".loc)
                    }
                    return
                }
            }
            let result = LCBuiltInJIT.prepareBlocking(timeout: 600)
            await MainActor.run {
                preparing = false
                if result.ok {
                    prepared = true
                    preparedText = result.summary
                    refreshStatus()
                } else {
                    prepared = false
                    preparedText = ""
                    showError(result.summary)
                }
            }
        }
    }

    /// The on-device pairing (iOS 27): advertise LiveContainer as a pairable
    /// host until the owner approves it in Settings › Developer Mode, then save
    /// the resulting RPPairing record as the pairing file. Tapping again cancels.
    private func pairThisPhone() {
        if selfPairing {
            selfPair?.cancel()
            return
        }
        selfPairing = true
        selfPairNote = "lc.jit.builtin.selfPairStarting".loc
        selfPairHold = ""
        let pair = LCSelfPair()
        selfPair = pair
        pair.onPublished = { [self] in
            self.selfPairNote = "lc.jit.builtin.selfPairWaiting".loc
        }
        pair.onContinued = { [self] running, failure in
            if running {
                self.selfPairHold = "lc.jit.builtin.selfPairContinued".loc
            } else if let failure = failure {
                self.selfPairHold = "lc.jit.builtin.selfPairShortWindow %@".localizeWithFormat(failure)
            } else {
                self.selfPairHold = ""
            }
        }
        pair.start { [self] result in
            self.selfPairing = false
            self.selfPair = nil
            self.selfPairNote = ""
            self.selfPairHold = ""
            switch result {
            case .success(let data):
                do {
                    try LCBuiltInJIT.savePairing(data)
                    self.pairingImported = true
                    self.prepared = nil
                    self.preparedText = ""
                } catch {
                    self.showError(error.localizedDescription)
                }
            case .failure(.cancelled):
                break
            case .failure(let failure):
                self.showError(Self.selfPairMessage(failure))
            }
        }
    }

    /// iOS has no public link to Developer Mode: on iOS 27 every `App-prefs:` page
    /// link lands on Settings' Apps list, so open the top level (Privacy &
    /// Security is one tap from there); on older systems try the page links
    /// first, and fall back to LiveContainer's own page in Settings.
    private func openDeveloperModeSettings() {
        let candidates: [String]
        if #available(iOS 27.0, *) {
            candidates = ["App-prefs:"]
        } else {
            candidates = ["App-prefs:root=Privacy&path=DEVELOPER_MODE", "App-prefs:root=Privacy", "App-prefs:"]
        }
        Task { @MainActor in
            for raw in candidates {
                if let url = URL(string: raw), await UIApplication.shared.open(url) { return }
            }
            if let url = URL(string: UIApplication.openSettingsURLString) {
                await UIApplication.shared.open(url)
            }
        }
    }

    private static func selfPairMessage(_ failure: LCSelfPair.Failure) -> String {
        switch failure {
        case .wiFi: return "lc.jit.builtin.selfPairWiFi".loc
        case .localNetwork: return "lc.jit.builtin.selfPairLocalNetwork".loc
        case .locked: return "lc.jit.builtin.selfPairLocked".loc
        case .timeout: return "lc.jit.builtin.selfPairTimeout".loc
        case .unavailable, .declined, .cancelled: return "lc.jit.builtin.selfPairFailed".loc
        }
    }

    private func showError(_ message: String) {
        errorMessage = message
        errorShown = true
    }
}
