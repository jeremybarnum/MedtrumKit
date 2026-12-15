//
//  MedtrumPumpManager+DeviceHandoff.swift
//  MedtrumKit
//
//  Lending the patch to another controller (Sport Mode): export, adopt, release, take, report,
//  and the delivered total both controllers audit against. Prototype for the Simulator rig.
//
//  A Medtrum patch knows no controller: whoever writes the base serial's key and a session token
//  is let in. The export carries both, so the patch cannot tell the two controllers apart. What
//  keeps one controller at a time is the host: the lender releases before the borrower takes.
//
//  A controller that was not told (the other started without it, or its stop is still on the way)
//  learns from the patch's own history: the patch numbers every record it writes and says in each
//  status which is the newest and which basal runs. At each connect this controller looks at what
//  is new since its last contact; a bolus or a temp basal it did not order is another controller's
//  (`PatchTrust`, "Another controller's marks" below), and it stops.
//

import Foundation
import LoopKit

extension MedtrumPumpState {
    /// What this controller keeps for itself: its CoreBluetooth handle for the base, and whether
    /// it has let the patch go.
    static let localKeys = ["peripheralIdentifier", "controlReleased", "trust"]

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
        // The lender ran the patch until now: the first connect takes what it finds as known.
        state.trust = PatchTrust(shared: true, expectsMarks: true)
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
        // From here another controller may run this patch: its history is checked at each connect.
        if !state.trust.shared {
            state.trust.shared = true
            notifyStateDidChange()
        }
        return SharedPluginConfiguration(managerIdentifier: pluginIdentifier, asOf: state.lastSync, state: state.shared)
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
        // After a release, or after a stop, another controller has run the patch and the host knows:
        // the next connect takes what it finds as known.
        if state.controlReleased || state.trust.detectedAt != nil {
            if state.trust.detectedAt != nil {
                trustLog.warning("[trust] taking control again after another controller was detected")
            }
            state.trust.expectsMarks = true
            state.trust.detectedAt = nil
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

    public var otherControllerDetectedAt: Date? {
        state.trust.detectedAt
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

// MARK: - Another controller's marks

private let trustLog = MedtrumLogger(category: "PatchTrust")

/// What this controller knows of the patch's history, kept to tell at the next connect whether
/// another controller has commanded the patch since. Local: never exported.
///
/// While this controller is connected nobody else is (the patch takes one connection), so all it
/// sees then is its own doing or the patch's. Another controller can act only between connections,
/// and what it does stays in the patch: a record per bolus and per basal segment, numbered, and the
/// running basal in every status. Times are the patch's own, so no two clocks are compared.
struct PatchTrust: RawRepresentable {
    typealias RawValue = [String: Any]

    /// A basal segment this controller set or saw begin, by the patch's start time. `minutes` is
    /// set for a temp basal of its own that it has not seen end: one the patch's history shows
    /// ended sooner was ended by another controller.
    struct Segment {
        let start: Date
        var minutes: Double?
    }

    /// A copy of this patch's login was handed out or adopted: another controller may run it.
    /// Only then does anything here stop this controller.
    var shared = false
    /// A take or an adopt: another controller ran the patch and the host knows. The next connect
    /// takes what it finds as known.
    var expectsMarks = false
    /// When this controller found another's marks and stopped. Cleared by `takeControl()`.
    var detectedAt: Date?
    /// The newest record this controller has accounted for.
    var storageSequence: Int?
    var segments: [Segment] = []
    /// This link has passed the check. Until then, on a shared patch, no status is taken from it:
    /// the patch pushes its status from the moment the link is up, before the check has looked.
    /// Not saved: each link starts unchecked.
    var linkChecked = false
    var acceptsStatus: Bool { !shared || linkChecked }

    init(shared: Bool = false, expectsMarks: Bool = false) {
        self.shared = shared
        self.expectsMarks = expectsMarks
    }

    init(rawValue: RawValue) {
        shared = rawValue["shared"] as? Bool ?? false
        expectsMarks = rawValue["expectsMarks"] as? Bool ?? false
        detectedAt = rawValue["detectedAt"] as? Date
        storageSequence = rawValue["storageSequence"] as? Int
        segments = (rawValue["segments"] as? [[String: Any]] ?? []).compactMap { raw in
            (raw["start"] as? Date).map { Segment(start: $0, minutes: raw["minutes"] as? Double) }
        }
    }

    var rawValue: RawValue {
        var raw: RawValue = ["shared": shared, "expectsMarks": expectsMarks]
        raw["detectedAt"] = detectedAt
        raw["storageSequence"] = storageSequence
        raw["segments"] = segments.map { segment -> [String: Any] in
            var raw: [String: Any] = ["start": segment.start]
            raw["minutes"] = segment.minutes
            return raw
        }
        return raw
    }

    func knows(_ start: Date) -> Segment? {
        segments.last { $0.start == start }
    }

    /// A basal segment began under this controller's eyes or by its command. Those before it have
    /// ended, and not by another controller.
    mutating func began(_ start: Date, minutes: Double?) {
        if let index = segments.lastIndex(where: { $0.start == start }) {
            if let minutes { segments[index].minutes = minutes }
            return
        }
        for index in segments.indices { segments[index].minutes = nil }
        segments.append(Segment(start: start, minutes: minutes))
        if segments.count > 8 { segments.removeFirst(segments.count - 8) }
    }
}

/// One entry of the patch's history, as far as this check reads it.
enum PatchRecord {
    case bolus(start: Date, requested: Double)
    case basal(start: Date, end: Date, type: BasalType, endReason: UInt8)
    case other
}

/// Reads one record of the patch's history by its number.
class GetRecordPacket: MedtrumBasePacket, MedtrumBasePacketProtocol {
    typealias T = PatchRecord

    let commandType: UInt8 = CommandType.GET_RECORD
    /// The 6-byte answer header, the 12-byte record header, the shortest record body and 5 trailing bytes.
    let mimimumDataSize: Int = 31

    let index: Int
    let patchId: UInt64

    init(index: Int, patchId: UInt64) {
        self.index = index
        self.patchId = patchId
    }

    func getRequestBytes() -> Data {
        UInt64(index).toData(length: 2) + patchId.toData(length: 2)
    }

    func parseResponse() -> PatchRecord {
        // The record follows the answer's header: marker, type at 2, serial, patch, number, then the body at 12.
        let record = 6, body = record + 12
        switch totalData[record + 2] {
        case 1 where totalData.count >= body + 12:
            return .bolus(start: Date.fromMedtrumSeconds(totalData.subdata(in: body + 4 ..< body + 8).toUInt64()),
                          requested: totalData.subdata(in: body + 8 ..< body + 10).toDouble() * 0.05)
        case 2 where totalData.count >= body + 10:
            return .basal(start: Date.fromMedtrumSeconds(totalData.subdata(in: body ..< body + 4).toUInt64()),
                          end: Date.fromMedtrumSeconds(totalData.subdata(in: body + 4 ..< body + 8).toUInt64()),
                          type: BasalType(rawValue: totalData[body + 8]) ?? .NONE,
                          endReason: totalData[body + 9])
        default:
            return .other
        }
    }
}

private extension BasalType {
    var isTemp: Bool { self == .ABSOLUTE_TEMP || self == .RELATIVE_TEMP }
}

extension MedtrumPumpManager {
    static let otherControllerMessage = "Another controller has used the patch"
    /// How many of the newest records one connect reads at most.
    static let recordsReadAtConnect = 30
    /// A temp basal of this controller's that ended this much before its time was ended by a command.
    static let tempBasalEndedEarlyBy: TimeInterval = 90

    /// A status read on a live link: all it shows is this controller's doing or the patch's own.
    func noteContact(_ status: SynchronizePacketResponse) {
        guard state.trust.acceptsStatus else { return }
        if let storage = status.storage { state.trust.storageSequence = Int(storage.sequence) }
        if let basal = status.basal { state.trust.began(basal.startTime, minutes: nil) }
    }

    /// The patch's answer to a basal command of this controller's names the segment it began.
    func noteOwnCommand(_ packet: Any, answer: Any) {
        switch answer {
        case let answer as SetTempBasalResponse:
            state.trust.began(answer.basalStartTime, minutes: (packet as? SetTempBasalPacket).map { $0.duration / 60 })
        case let answer as CancelTempBasalPacketResponse:
            state.trust.began(answer.basalStartTime, minutes: nil)
        case let answer as SetBasalProfilePacketResponse:
            state.trust.began(answer.basalStartTime, minutes: nil)
        default:
            break
        }
    }

    /// At a connect, before anything else is made of the patch's status: has another controller
    /// commanded the patch since this one's last contact? Then this controller stops: the connect is
    /// refused, nothing more is sent, and the host reads `otherControllerDetectedAt`. `record` reads
    /// one record of the patch's history, nil when it cannot be read.
    func refusesPatch(showing status: SynchronizePacketResponse, record: (Int) -> PatchRecord?) -> Bool {
        guard state.trust.detectedAt == nil else { return true }
        let status = status.validated(expectedPatchId: state.patchId.toUInt64())
        let newest = status.storage.map { Int($0.sequence) }
        trustLog.info("[trust] connect: shared \(state.trust.shared), expects marks \(state.trust.expectsMarks), "
            + "records seen \(state.trust.storageSequence.map(String.init) ?? "none"), newest \(newest.map(String.init) ?? "none"), "
            + "basal type \(status.basal.map { String($0.type.rawValue) } ?? "none") from \(status.basal.map { "\($0.startTime)" } ?? "-") "
            + "(\(status.basal.flatMap { state.trust.knows($0.startTime) } != nil ? "known" : "not known")), "
            + "known starts \(state.trust.segments.map { "\($0.start)" }.joined(separator: ", ")), invalid \(status.invalidPayload)")
        guard state.trust.shared, !status.invalidPayload else {
            state.trust.linkChecked = true
            return false
        }
        if state.trust.expectsMarks {
            state.trust.expectsMarks = false
            state.trust.segments = []
            state.trust.storageSequence = newest
            state.trust.linkChecked = true
            return false
        }
        guard let evidence = otherControllerEvidence(in: status, newest: newest, record: record) else {
            state.trust.linkChecked = true
            return false
        }
        state.trust.detectedAt = Date()
        trustLog.warning("[trust] another controller has used the patch: \(evidence). Nothing is sent until control is taken again")
        notifyStateDidChange()
        return true
    }

    private func otherControllerEvidence(in status: SynchronizePacketResponse, newest: Int?, record: (Int) -> PatchRecord?) -> String? {
        if let bolus = status.bolus, !bolus.completed, state.bolusDose == nil {
            return "a bolus is being given that this controller did not send"
        }
        if let basal = status.basal, basal.type.isTemp, state.trust.knows(basal.startTime) == nil {
            return String(format: "a temp basal of %.2f U/hr is running that this controller did not set", basal.rate)
        }
        // No record accounted for yet: this connect is the first look at the history.
        guard let seen = state.trust.storageSequence, let newest, newest > seen else { return nil }
        var ownBolus = state.bolusDose?.value
        for index in max(seen + 1, newest - Self.recordsReadAtConnect + 1) ... newest {
            switch record(index) {
            case let .bolus(_, requested):
                // One bolus of this controller's own may have ended while it was away.
                if let own = ownBolus, abs(own - requested) < 0.025 {
                    ownBolus = nil
                } else {
                    return String(format: "record %d is a bolus of %.2f U this controller did not send", index, requested)
                }
            case let .basal(start, end, type, endReason) where type.isTemp:
                guard let known = state.trust.knows(start) else {
                    return "record \(index) is a temp basal this controller did not set"
                }
                // Reason 0: it ran out, or a command ended it. The patch's own stops say otherwise.
                if let minutes = known.minutes, endReason == 0,
                   end.timeIntervalSince(start) < minutes * 60 - Self.tempBasalEndedEarlyBy {
                    return String(format: "record %d shows this controller's temp basal ended after %.0f of %.0f min, by a command it did not send",
                                  index, end.timeIntervalSince(start) / 60, minutes)
                }
            default:
                break
            }
        }
        return nil
    }
}

private extension Data {
    var nonEmpty: Data? { isEmpty ? nil : self }
}
