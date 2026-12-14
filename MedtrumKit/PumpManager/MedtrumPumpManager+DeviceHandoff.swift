//
//  MedtrumPumpManager+DeviceHandoff.swift
//  MedtrumKit
//
//  Lending the patch to another controller (Sport Mode): export, adopt, release, take, report,
//  and the delivered total both controllers audit against. Prototype for the Simulator rig.
//
//  A Medtrum patch knows no controller: whoever writes the base serial's key and a session token
//  is let in. The export carries both, so the patch cannot tell the two controllers apart, and
//  nothing on the wire shows that another controller has used it (`otherControllerDetectedAt` is
//  always nil). What keeps one controller at a time is the host: the lender releases before the
//  borrower takes.
//

import Foundation
import LoopKit

extension MedtrumPumpState {
    /// What this controller keeps for itself: its CoreBluetooth handle for the base, and whether
    /// it has let the patch go.
    static let localKeys = ["peripheralIdentifier", "controlReleased"]

    /// For another controller: the patch's facts and the means to log in, none of this
    /// controller's relationship to it. An in-flight bolus stays with this controller, which
    /// books it.
    var shared: [String: Any] {
        var raw = rawValue
        Self.localKeys.forEach { raw[$0] = nil }
        raw["bolusDose"] = nil
        return raw
    }

    /// For the controller that let the patch go: the shared facts without the login.
    var reported: [String: Any] {
        var raw = shared
        raw["sessionToken"] = nil
        raw["backupSessionToken"] = nil
        return raw
    }

    static func adopted(_ configuration: SharedPluginConfiguration, localState: [String: Any]?) -> MedtrumPumpState? {
        guard configuration.managerIdentifier == "Medtrum" else { return nil }
        var state = MedtrumPumpState(rawValue: configuration.state)
        guard !state.pumpSN.isEmpty else { return nil }
        state.peripheralIdentifier = handle(in: localState, forSerial: state.pumpSN)
        state.controlReleased = false
        state.isConnected = false
        return state
    }

    static func handle(in localState: [String: Any]?, forSerial serial: Data) -> UUID? {
        guard let localState, localState["pumpSN"] as? Data == serial else { return nil }
        return (localState["peripheralIdentifier"] as? String).flatMap(UUID.init(uuidString:))
    }

    /// A patch past setup and not yet ended.
    var hasRunningPatch: Bool {
        !patchId.isEmpty && !pumpState.isSetup && pumpState != .stopped && pumpState != .expired
    }
}

// MARK: - Configuration sharing

extension MedtrumPumpManager: PluginConfigurationSharing {
    public func exportConfiguration() -> SharedPluginConfiguration {
        SharedPluginConfiguration(managerIdentifier: pluginIdentifier, asOf: state.lastSync, state: state.shared)
    }

    public var localState: [String: Any]? {
        guard !state.pumpSN.isEmpty, let handle = state.peripheralIdentifier else { return nil }
        return ["pumpSN": state.pumpSN, "peripheralIdentifier": handle.uuidString]
    }
}

// MARK: - Exclusive control

extension MedtrumPumpManager: ExclusiveDeviceControl {
    public var isControlReleased: Bool {
        state.controlReleased
    }

    public var hasDevice: Bool {
        state.hasRunningPatch
    }

    /// Stops bidding for the base; serial, token and handle are kept.
    public func releaseControl() {
        guard !state.controlReleased else { return }
        state.controlReleased = true
        notifyStateDidChange()
        bluetooth.releaseLink()
        logDeviceCommunication("[release] control released; the link is dropped and not reconnected", type: .connection)
    }

    /// Lifts a release and connects: by the handle when this controller has one, else by a scan
    /// for the base's serial (foreground only).
    public func takeControl() {
        if state.controlReleased {
            state.controlReleased = false
            notifyStateDidChange()
        }
        logDeviceCommunication("[take] connecting\(state.peripheralIdentifier == nil ? " (search)" : "")", type: .connection)
        syncPumpData { [weak self] synced in
            guard let self else { return }
            self.logDeviceCommunication("[take] \(synced != nil ? "patch answered" : "no answer yet")", type: .connection)
            if synced != nil {
                self.pumpDelegate.notify { delegate in
                    await delegate?.deviceManagerControlDidBecomeReady(self)
                }
            }
        }
    }

    public var isControlReady: Bool {
        bluetooth.isConnected
    }

    public static func takeControlNeedsSearch(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) -> Bool {
        guard let serial = MedtrumPumpState(rawValue: configuration.state).pumpSN.nonEmpty else { return false }
        return MedtrumPumpState.handle(in: localState, forSerial: serial) == nil
    }

    public func exportStateReport() -> DeviceStateReport {
        DeviceStateReport(managerIdentifier: pluginIdentifier, asOf: state.lastSync,
                          state: state.hasRunningPatch ? ["patch": state.reported] : [:])
    }

    /// The borrower's latest report, taken on while released. Same patch: its facts. No patch or
    /// another patch: this copy keeps its own and says so; nothing is booked either way.
    public func syncDeviceState(from report: DeviceStateReport) async {
        guard state.controlReleased, report.managerIdentifier == pluginIdentifier else { return }
        guard let raw = report.state["patch"] as? [String: Any] else {
            logDeviceCommunication("[release] the other controller reports no patch; this copy is kept", type: .connection)
            return
        }
        let reported = MedtrumPumpState(rawValue: raw)
        guard reported.patchId == state.patchId, reported.pumpSN == state.pumpSN else {
            logDeviceCommunication("[release] the other controller reports a different patch; this copy is kept", type: .connection)
            return
        }
        state.pumpState = reported.pumpState
        state.reservoir = reported.reservoir
        state.battery = reported.battery
        state.lastSync = reported.lastSync
        state.pumpTime = reported.pumpTime
        state.pumpTimeSyncedAt = reported.pumpTimeSyncedAt
        state.basalState = reported.basalState
        state.basalDose = reported.basalDose
        state.bolusDose = nil
        notifyStateDidChange()
        logDeviceCommunication("[release] patch state brought up to date from the other controller's report", type: .connection)
    }
}

// MARK: - Delivered-total odometer

extension MedtrumPumpManager: PumpDeliveryOdometer {
    /// The patch reports what is left, in 0.05 U steps; what it has given is what it held at the
    /// first read after activation less that. Both controllers carry the same starting figure.
    public var deliveredUnits: (units: Double, at: Date)? {
        guard state.hasRunningPatch, let initial = state.initialReservoir else { return nil }
        return (max(0, initial - state.reservoir), state.lastSync)
    }

    public var deliveryPulseUnits: Double { 0.05 }

    public func refreshDeliveredUnits() async -> Bool {
        await withCheckedContinuation { done in
            syncPumpData { synced in done.resume(returning: synced != nil) }
        }
    }

    /// Only this controller's own bolus: the patch says a bolus runs and how much it has given,
    /// not how much was asked for.
    public var bolusUnderWayEndsAt: Date? {
        guard let dose = state.bolusDose, dose.estimatedEndDate > Date() else { return nil }
        return dose.estimatedEndDate
    }
}

private extension Data {
    var nonEmpty: Data? { isEmpty ? nil : self }
}
