//
//  MedtrumPumpManager+DeviceHandoff.swift
//  MedtrumKit
//
//  Sharing the patch with another controller: export, adopt, release, take, report, the delivered
//  total both controllers audit against, and the check that tells when the other has used the patch.
//
//  A Medtrum patch does not tell controllers apart: the export carries the login, and whoever
//  holds it is let in. The host keeps one controller at a time (one releases before the other
//  takes). A controller that was not told learns from the patch's own history, read at each
//  connect ("The other controller's marks", below).
//

import Foundation
import LoopKit

extension MedtrumPumpState {
    /// What this controller keeps for itself: its CoreBluetooth handle for the base, whether it has
    /// let the patch go, how it was set up, and what it knows of the patch's history.
    static let localKeys = ["peripheralIdentifier", "controlReleased", "passedConfiguration", "trust"]

    /// For another controller: the patch's facts and the means to log in, none of this
    /// controller's relationship to it. An in-flight bolus stays with this controller, which
    /// books it.
    var shared: [String: Any] {
        var raw = rawValue
        Self.localKeys.forEach { raw[$0] = nil }
        raw["bolusDose"] = nil
        raw["historyKnown"] = trust.historyKnown
        return raw
    }

    /// For the controller that let the patch go: the shared facts without the login.
    var reported: [String: Any] {
        var raw = shared
        raw["sessionToken"] = nil
        raw["backupSessionToken"] = nil
        raw["historyKnown"] = nil
        return raw
    }

    static func adopted(_ configuration: SharedPluginConfiguration, localState: [String: Any]?) -> MedtrumPumpState? {
        guard configuration.managerIdentifier == "Medtrum" else { return nil }
        var state = MedtrumPumpState(rawValue: configuration.state)
        guard !state.pumpSN.isEmpty else { return nil }
        state.peripheralIdentifier = handle(in: localState, forSerial: state.pumpSN)
        state.controlReleased = false
        state.passedConfiguration = true
        state.isConnected = false
        // The exporter ran the patch until now: the first connect takes what it finds as known.
        state.trust = PatchTrust(patchId: state.patchId, shared: true, expectsMarks: true)
        state.trust.historyKnown = configuration.state["historyKnown"] as? PatchTrust.RawValue ?? [:]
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
        forgetAnotherPatch()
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
        log.info("[release] control released; the link is dropped and not reconnected")
    }

    /// Lifts a release and connects: by the handle when this controller has one, else by a scan
    /// for the base's serial (foreground only).
    public func takeControl() {
        // After a release or a stop the other controller has run the patch, and the host knows: the
        // next connect takes what it finds as known.
        if let why = notInControl {
            log.info("[take] taking control again (was: \(why))")
            state.trust.expectsMarks = true
            state.trust.detectedAt = nil
            state.controlReleased = false
            notifyStateDidChange()
        }
        log.info("[take] connecting\(state.peripheralIdentifier == nil ? " (search)" : "")")
        syncPumpData { [weak self] synced in
            guard let self else { return }
            log.info("[take] \(synced != nil ? "patch answered" : "no answer yet")")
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
            log.info("[release] the other controller reports no patch; this copy is kept")
            return
        }
        let reported = MedtrumPumpState(rawValue: raw)
        guard reported.patchId == state.patchId, reported.pumpSN == state.pumpSN else {
            log.info("[release] the other controller reports a different patch; this copy is kept")
            return
        }
        state.pumpState = reported.pumpState
        state.reservoir = reported.reservoir
        state.reservoirReadAt = reported.reservoirReadAt
        state.battery = reported.battery
        state.lastSync = reported.lastSync
        state.pumpTime = reported.pumpTime
        state.pumpTimeSyncedAt = reported.pumpTimeSyncedAt
        state.basalState = reported.basalState
        state.basalDose = reported.basalDose
        state.bolusDose = nil
        notifyStateDidChange()
        log.info("[release] patch state brought up to date from the other controller's report")
    }
}

// MARK: - Delivered-total odometer

extension MedtrumPumpManager: PumpDeliveryOdometer {
    /// The patch reports what is left, in 0.05 U steps; what it has given is what it held at the
    /// first read after activation less that. Both controllers carry the same starting figure.
    public var deliveredUnits: (units: Double, at: Date)? {
        guard state.hasRunningPatch, let initial = state.initialReservoir else { return nil }
        return (max(0, initial - state.reservoir), state.reservoirReadAt)
    }

    /// The host rounds each temp basal down to a whole number of these. The patch doses in 0.05 U steps but carries
    /// the part of a step left at a temp's end over to what runs next, so 0.05 would leave insulin unexplained
    public var deliveryPulseUnits: Double { 0.001 }

    public func refreshDeliveredUnits() async -> Bool {
        await withCheckedContinuation { done in
            let asked = Date.now
            syncPumpData { synced in done.resume(returning: synced != nil && self.state.reservoirReadAt >= asked) }
        }
    }

    /// This controller's own bolus, or another's that the last status showed running, asked for or sent by
    /// the patch itself. The patch does not say how much of that one is left: a minute is given, and the
    /// next status says whether it still runs.
    public var bolusUnderWayEndsAt: Date? {
        let end = state.bolusDose?.estimatedEndDate ?? state.trust.othersBolusSeenAt?.addingTimeInterval(60)
        return end.flatMap { $0 > Date() ? $0 : nil }
    }
}

// MARK: - The other controller's marks

private let log = MedtrumLogger(category: "DeviceHandoff")

/// What this controller knows of the patch's history, kept to tell at the next connect whether
/// another controller has commanded the patch since. Local: never exported.
///
/// Another controller can act only while this one is not connected, and what it does stays in the
/// patch: a numbered record per bolus and per basal segment, and the running basal in every status.
/// Times are the patch's own, so no two clocks are compared.
struct PatchTrust: RawRepresentable {
    typealias RawValue = [String: Any]

    /// A basal segment this controller set or saw begin, by the patch's start time. `minutes` is
    /// set for a temp basal of its own that it has not seen end.
    struct Segment {
        let start: Date
        var minutes: Double?
    }

    /// The patch this is about. A new patch has a new login, which nobody else holds.
    var patchId = Data()
    /// The login was exported or adopted: another controller may run the patch. Only then does
    /// anything here stop this controller.
    var shared = false
    /// A take or an adopt: the next connect takes what it finds as known.
    var expectsMarks = false
    /// When this controller found another's marks and stopped. Cleared by `takeControl()`.
    var detectedAt: Date?
    /// The newest record this controller has accounted for.
    var storageSequence: Int?
    var segments: [Segment] = []
    /// A bolus of this controller's whose record it has not accounted for: its units, and the
    /// newest record when it was sent.
    var ownBolus: (units: Double, after: Int)?
    /// A basal command of this controller's went unanswered: the patch may have taken it, so the
    /// next connect does not count an unknown temp basal against another controller.
    var unansweredBasal = false
    /// Doses of a time before the patch was shared, under the names they were reported by then
    /// (MedtrumPumpManager+OthersDoses).
    var clockNamed: [ClockNamed] = []
    /// What of the other controllers' doses on this patch could not be read.
    var missing: [String] = []
    /// A bolus this controller did not send was running when the patch last showed it: its record is
    /// still to be read.
    var othersBolusSeenAt: Date?

    struct ClockNamed {
        let type: DoseType
        let start: Date
        let name: String
    }

    /// What the other controller needs to read on from here, and to know a dose by its name.
    var historyKnown: RawValue {
        get {
            var raw: RawValue = ["clockNamed": clockNamed.map { ["type": $0.type.rawValue, "start": $0.start, "name": $0.name] as [String: Any] }]
            raw["storageSequence"] = storageSequence
            return raw
        }
        set {
            storageSequence = newValue["storageSequence"] as? Int
            clockNamed = (newValue["clockNamed"] as? [[String: Any]] ?? []).compactMap { raw in
                guard let type = (raw["type"] as? String).flatMap(DoseType.init(rawValue:)), let start = raw["start"] as? Date,
                      let name = raw["name"] as? String else { return nil }
                return ClockNamed(type: type, start: start, name: name)
            }
        }
    }

    init(patchId: Data = Data(), shared: Bool = false, expectsMarks: Bool = false) {
        self.patchId = patchId
        self.shared = shared
        self.expectsMarks = expectsMarks
    }

    init(rawValue: RawValue) {
        patchId = rawValue["patchId"] as? Data ?? Data()
        shared = rawValue["shared"] as? Bool ?? false
        expectsMarks = rawValue["expectsMarks"] as? Bool ?? false
        detectedAt = rawValue["detectedAt"] as? Date
        missing = rawValue["missing"] as? [String] ?? []
        othersBolusSeenAt = rawValue["othersBolusSeenAt"] as? Date
        historyKnown = rawValue["historyKnown"] as? RawValue ?? ["storageSequence": rawValue["storageSequence"] as Any]
        segments = (rawValue["segments"] as? [[String: Any]] ?? []).compactMap { raw in
            (raw["start"] as? Date).map { Segment(start: $0, minutes: raw["minutes"] as? Double) }
        }
        if let units = rawValue["ownBolusUnits"] as? Double, let after = rawValue["ownBolusAfter"] as? Int {
            ownBolus = (units, after)
        }
        unansweredBasal = rawValue["unansweredBasal"] as? Bool ?? false
    }

    var rawValue: RawValue {
        var raw: RawValue = ["patchId": patchId, "shared": shared, "expectsMarks": expectsMarks,
                             "unansweredBasal": unansweredBasal]
        raw["detectedAt"] = detectedAt
        raw["historyKnown"] = historyKnown
        raw["missing"] = missing
        raw["othersBolusSeenAt"] = othersBolusSeenAt
        raw["segments"] = segments.map { segment -> [String: Any] in
            var raw: [String: Any] = ["start": segment.start]
            raw["minutes"] = segment.minutes
            return raw
        }
        raw["ownBolusUnits"] = ownBolus?.units
        raw["ownBolusAfter"] = ownBolus?.after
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

/// One entry of the patch's history. Times are the patch's own.
enum PatchRecord {
    case bolus(start: Date, requested: Double, delivered: Double)
    case basal(start: Date, end: Date, type: BasalType, endReason: UInt8, rate: Double, delivered: Double)
    /// An alarm, a day's total: no dose.
    case other
    /// Not the record asked for, or damaged: it may have been a dose.
    case unreadable
}

/// Reads one record of the patch's history by its number.
class GetRecordPacket: MedtrumBasePacket, MedtrumBasePacketProtocol {
    typealias T = PatchRecord

    let commandType: UInt8 = CommandType.GET_RECORD
    /// The 6-byte answer header and the 12-byte record header.
    let mimimumDataSize: Int = 18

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
        // After the answer's header: marker, the record's length, type at 2, serial, patch at 8, number at
        // 10, then the body at 12.
        let record = 6, body = record + 12
        let end = record + Int(totalData[record + 1])
        guard totalData[record] == 0xAA, end >= body, totalData.count >= end,
              totalData.subdata(in: record + 8 ..< record + 10).toUInt64() == patchId & 0xFFFF,
              totalData.subdata(in: record + 10 ..< body).toUInt64() == UInt64(index)
        else { return .unreadable }

        /// The body is whole: with the checksum newer patches end a record in, that is right. The answers of
        /// older ones end with the body.
        func holds(_ size: Int) -> Bool {
            guard end >= body + size + 4 else { return end >= body + size }
            return totalData.subdata(in: end - 4 ..< end).toUInt64() == UInt64(Self.checksum(totalData[record ..< end - 4]))
        }
        func date(_ offset: Int) -> Date { Date.fromMedtrumSeconds(totalData.subdata(in: body + offset ..< body + offset + 4).toUInt64()) }
        func units(_ offset: Int) -> Double { totalData.subdata(in: body + offset ..< body + offset + 2).toDouble() * 0.05 }
        // 65 and 66 are 1 and 2 with a flag nobody has decoded; the body is the same.
        switch totalData[record + 2] {
        case 1, 65:
            guard holds(28) else { return .unreadable }
            return .bolus(start: date(4), requested: units(8), delivered: units(10))
        case 2, 66:
            guard holds(16) else { return .unreadable }
            return .basal(start: date(0), end: date(4), type: BasalType(rawValue: totalData[body + 8]) ?? .NONE,
                          endReason: totalData[body + 9], rate: units(10), delivered: units(12))
        default:
            return .other
        }
    }

    /// CRC-32/MPEG-2.
    static func checksum(_ data: Data) -> UInt32 {
        data.reduce(UInt32.max) { crc, byte in
            (0 ..< 8).reduce(crc ^ UInt32(byte) << 24) { crc, _ in
                crc & 0x8000_0000 != 0 ? crc << 1 ^ 0x04C1_1DB7 : crc << 1
            }
        }
    }
}

extension MedtrumPumpManager {
    /// How many of the newest records one connect reads at most.
    static let recordsReadAtConnect = 30
    /// A temp basal of this controller's that ended this much before its time was ended by a command.
    static let tempBasalEndedEarlyBy: TimeInterval = 90

    /// Why this controller may not use the patch now; nil when it may.
    var notInControl: String? {
        if state.trust.detectedAt != nil {
            return String(localized: "Another controller has used the patch", comment: "MedtrumError: the patch's history shows another controller's commands")
        }
        if state.controlReleased {
            return String(localized: "The patch is with another controller", comment: "MedtrumError: this controller has let the patch go")
        }
        return nil
    }

    /// What is known is about one patch: for a new one it starts empty.
    private func forgetAnotherPatch() {
        if state.trust.patchId != state.patchId { state.trust = PatchTrust(patchId: state.patchId) }
    }

    /// A status taken on a checked link: all it shows is this controller's doing or the patch's own.
    func noteContact(_ status: SynchronizePacketResponse) {
        forgetAnotherPatch()
        if othersBolusRuns(in: status) { state.trust.othersBolusSeenAt = Date() }
        if let storage = status.storage {
            let newest = Int(storage.sequence)
            // The record of another controller's bolus is still to be read (OthersDoses).
            if state.trust.othersBolusSeenAt == nil { state.trust.storageSequence = newest }
            // Its bolus is over and a record has been written since it was sent.
            if let own = state.trust.ownBolus, state.bolusDose == nil, newest > own.after { state.trust.ownBolus = nil }
        }
        if let basal = status.basal { state.trust.began(basal.startTime, minutes: nil) }
    }

    /// What a command of this controller's leaves in the patch's history: the basal segment the
    /// answer names, or its bolus. With no answer the patch may still have taken the command.
    func noteOwnCommand(_ packet: Any, answer: Any?) {
        switch (packet, answer) {
        case let (packet as SetTempBasalPacket, answer as SetTempBasalResponse):
            state.trust.began(answer.basalStartTime, minutes: packet.duration / 60)
        case let (_, answer as CancelTempBasalPacketResponse):
            state.trust.began(answer.basalStartTime, minutes: nil)
        case let (_, answer as SetBasalProfilePacketResponse):
            state.trust.began(answer.basalStartTime, minutes: nil)
        case let (packet as SetBolusPacket, _):
            state.trust.ownBolus = (packet.bolusAmount, state.trust.storageSequence ?? 0)
        case (is SetTempBasalPacket, nil), (is CancelTempBasalPacket, nil), (is SetBasalProfilePacket, nil):
            state.trust.unansweredBasal = true
        default:
            break
        }
    }

    /// At a connect, before anything is made of the patch's status: may this controller go on?
    /// On a shared patch it may not when the history shows a command it did not send (it then
    /// stops until `takeControl()`, and the host reads `otherControllerDetectedAt`), nor when the
    /// status cannot be read. `record` reads one record of the history, nil when it cannot.
    func historyCheck(of status: SynchronizePacketResponse, record: (Int) -> PatchRecord?) -> MedtrumConnectError? {
        forgetAnotherPatch()
        if let why = notInControl { return .notInControl(localizedError: why) }
        guard state.trust.shared else { return nil }
        let status = status.validated(expectedPatchId: state.patchId.toUInt64())
        guard !status.invalidPayload else {
            return .failedToCompleteAuthorizationFlow(localizedError: "the status of a shared patch could not be read")
        }
        let newest = status.storage.map { Int($0.sequence) }
        if state.trust.expectsMarks {
            // What the other controller gave is reported before this status, whose total includes it.
            if let newest, !takeOthersDoses(status: status, newest: newest, record: record) {
                return .failedToCompleteAuthorizationFlow(localizedError: "the link went down while the patch's history was read")
            }
            state.trust.expectsMarks = false
            state.trust.segments = []
            state.trust.storageSequence = newest
            state.trust.ownBolus = nil
            state.trust.unansweredBasal = false
            return nil
        }
        settleOthersBolus(status: status, record: record)
        guard let evidence = otherControllerEvidence(in: status, newest: newest, record: record) else {
            state.trust.unansweredBasal = false
            return nil
        }
        state.trust.detectedAt = Date()
        log.warning("[trust] another controller has used the patch: \(evidence). Nothing is sent until control is taken again")
        notifyStateDidChange()
        return notInControl.map { .notInControl(localizedError: $0) }
    }

    private func otherControllerEvidence(in status: SynchronizePacketResponse, newest: Int?, record: (Int) -> PatchRecord?) -> String? {
        if let bolus = status.bolus, !bolus.completed, state.trust.ownBolus == nil, state.trust.othersBolusSeenAt == nil {
            return "a bolus is being given that this controller did not send"
        }
        // A temp basal this controller does not know is another's, unless a basal command of its
        // own went unanswered.
        let ownUnknown = state.trust.unansweredBasal
        if let basal = status.basal, basal.type.isTempBasal(), state.trust.knows(basal.startTime) == nil, !ownUnknown {
            return String(format: "a temp basal of %.2f U/hr is running that this controller did not set", basal.rate)
        }
        // No record accounted for yet: this connect is the first look at the history.
        guard let seen = state.trust.storageSequence, let newest, newest > seen else { return nil }
        for index in max(seen + 1, newest - Self.recordsReadAtConnect + 1) ... newest {
            switch record(index) {
            case let .bolus(_, requested, _):
                // Its own bolus may have ended while it was away.
                guard let own = state.trust.ownBolus, abs(own.units - requested) < 0.025 else {
                    return String(format: "record %d is a bolus of %.2f U this controller did not send", index, requested)
                }
                state.trust.ownBolus = nil
            case let .basal(start, end, type, endReason, _, _) where type.isTempBasal():
                guard let known = state.trust.knows(start) else {
                    if ownUnknown { continue }
                    return "record \(index) is a temp basal this controller did not set"
                }
                // Reason 0: it ran out, or a command ended it. The patch's own stops say otherwise.
                if let minutes = known.minutes, endReason == 0, !ownUnknown,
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
