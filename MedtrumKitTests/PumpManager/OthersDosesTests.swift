import LoopKit
@testable import MedtrumKit
import XCTest

/// The doses another controller gave, read from the patch's history at a take and reported to the host.
final class OthersDosesTests: XCTestCase {
    private let patch: UInt64 = 146
    /// Whole seconds, as the patch's clock.
    private let now = Date.fromMedtrumSeconds(UInt64(Date.now.timeIntervalSince1970 - baseUnix))
    private var host: Host!
    private var phone: MedtrumPumpManager!
    private var records: [Int: PatchRecord] = [:]
    private var reads: [Int] = []

    override func setUp() {
        host = Host()
        phone = manager(MedtrumPumpState(nil))
        phone.state.pumpState = .active
        phone.state.patchSessionEnded = false
        phone.state.patchId = patch.toData(length: 4)
        phone.state.pumpSN = Data([1, 2, 3, 4])
        phone.state.trust = PatchTrust(patchId: phone.state.patchId, shared: true, expectsMarks: true)
        phone.state.trust.storageSequence = 10
    }

    private func manager(_ state: MedtrumPumpState) -> MedtrumPumpManager {
        let manager = MedtrumPumpManager(state: state, bluetooth: BluetoothManager(knownPeripheralIdentifier: nil, restoresState: false))
        manager.pumpManagerDelegate = host
        return manager
    }

    private func status(newest: Int, basal: (type: BasalType, start: Date, rate: Double)? = nil, bolus: (done: Bool, units: Double)? = nil) -> SynchronizePacketResponse {
        var status = SynchronizePacketResponse(state: .active, activeAlarms: [])
        status.storage = StorageData(sequence: Double(newest), patchId: Double(patch))
        status.basal = basal.map { BasalData(type: $0.type, sequence: 0, patchId: Double(patch), startTime: $0.start, rate: $0.rate, delivery: 0) }
        status.bolus = bolus.map { BolusData(type: 1, completed: $0.done, delivered: $0.units) }
        return status
    }

    private func check(_ status: SynchronizePacketResponse, by manager: MedtrumPumpManager? = nil) -> MedtrumConnectError? {
        (manager ?? phone).historyCheck(of: status) { index in
            self.reads.append(index)
            return self.records[index]
        }
    }

    /// What the host was given, once every call before has reached it.
    private func batches(_ manager: MedtrumPumpManager? = nil) -> [[NewPumpEvent]] {
        let reached = expectation(description: "delegate")
        (manager ?? phone).pumpDelegate.notify { _ in reached.fulfill() }
        wait(for: [reached], timeout: 2)
        return host.batches
    }

    private func at(_ minutes: Double) -> Date { now.addingTimeInterval(minutes * 60) }
    private func temp(_ from: Double, _ to: Double, _ rate: Double, _ units: Double) -> PatchRecord {
        .basal(start: at(from), end: at(to), type: .ABSOLUTE_TEMP, endReason: 0, rate: rate, delivered: units)
    }

    /// The host rounds each temp down to whole `deliveryPulseUnits` and takes 0.2 U it can't explain for insulin
    /// nobody recorded: eight hours of 5-minute temps must stay inside that, even if every one loses a whole unit
    func testRoundingEachTempStaysInsideWhatTheHostAllows() {
        XCTAssertLessThan(8 * 12 * phone.deliveryPulseUnits, 0.1)
    }

    func testEachDoseIsReportedOnceWithWhatWasDelivered() {
        records = [11: temp(-40, -35, 1.2, 0.1), 12: .bolus(start: at(-34), requested: 2, delivered: 1.45), 13: .other]
        XCTAssertNil(check(status(newest: 13, basal: (.STANDARD, at(-35), 1))))

        let events = batches().flatMap { $0 }
        let bolus = events.filter { $0.dose?.type == .bolus }
        XCTAssertEqual(bolus.count, 1)
        XCTAssertEqual(bolus.first?.dose?.startDate, at(-34))
        XCTAssertEqual(bolus.first?.dose?.programmedUnits, 2)
        XCTAssertEqual(bolus.first?.dose?.deliveredUnits, 1.45)
        XCTAssertEqual(bolus.first?.dose?.isMutable, false)
        let temps = events.filter { $0.dose?.type == .tempBasal }
        XCTAssertEqual(temps.count, 1)
        XCTAssertEqual(temps.first?.dose?.startDate, at(-40))
        XCTAssertEqual(temps.first?.dose?.endDate, at(-35))
        XCTAssertEqual(temps.first?.dose?.unitsPerHour, 1.2)
        XCTAssertEqual(temps.first?.dose?.deliveredUnits, 0.1)
        // The schedule after it is reported too: it ends a copy of the temp basal with its full length.
        XCTAssertEqual(events.last?.dose?.type, .basal)
        XCTAssertEqual(events.last?.date, at(-35))
        XCTAssertNil(phone.othersDosesMissing)
        XCTAssertEqual(phone.state.trust.storageSequence, 13)

        // The next connect reads nothing again.
        reads = []
        XCTAssertNil(check(status(newest: 13, basal: (.STANDARD, at(-35), 1))))
        XCTAssertEqual(reads, [])
    }

    func testBothControllersNameADoseAlike() {
        // The controller that commands it has the patch's start from the answer...
        let own = UnfinalizedDose(doseId: nil, units: 2, duration: 80, activationType: .automatic, insulinType: nil)
        phone.nameOwnDose(own, patchStart: at(-3))
        // ...and the other reads it in the record.
        records = [11: .bolus(start: at(-3), requested: 2, delivered: 2)]
        XCTAssertNil(check(status(newest: 11)))
        XCTAssertEqual(batches().first?.first?.raw, NewPumpEvent.bolus(unfinalizedDose: own).raw)
    }

    func testADoseFromBeforeThePatchWasSharedKeepsItsName() {
        phone.state.trust.shared = false
        let own = UnfinalizedDose(doseId: nil, tempRate: 1.5, duration: 1800, insulinType: nil, automatic: true)
        phone.nameOwnDose(own, patchStart: at(0))
        XCTAssertNil(own.sharedName)
        let name = NewPumpEvent.tempBasal(dose: own.toDoseEntry(isMutable: true)).raw
        XCTAssertEqual(name, Data("tempBasal 1.5 \(ISO8601DateFormatter().string(from: own.startDate))".utf8))

        // The borrower reads its record and reports it by the same name.
        phone.state.basalDose = own
        let watch = manager(MedtrumPumpState.adopted(phone.exportConfiguration(), localState: nil)!)
        records = [11: temp(0, 2, 1.5, 0.05)]
        XCTAssertNil(check(status(newest: 11, basal: (.STANDARD, at(2), 1)), by: watch))
        XCTAssertEqual(batches(watch).last?.first { $0.dose?.type == .tempBasal }?.raw, name)
    }

    /// The schedule's record between two temp basals: the first is cancelled, then the second set.
    private func schedule(_ from: Double, _ to: Double) -> PatchRecord {
        .basal(start: at(from), end: at(to), type: .STANDARD, endReason: 0, rate: 1.2, delivered: 0)
    }

    func testAScheduleOfNoLengthBetweenTwoTempBasalsIsNotReported() {
        records = [11: temp(-10, -9, 5.15, 0.1), 12: schedule(-9, -9), 13: temp(-9, -5, 5.25, 0.35)]
        XCTAssertNil(check(status(newest: 13, basal: (.STANDARD, at(-5), 1.2))))
        let events = batches().flatMap { $0 }
        XCTAssertEqual(events.filter { $0.dose?.type == .tempBasal }.map(\.date), [at(-10), at(-9)])
        // The host takes a basal at the second a temp basal starts as that one's end.
        XCTAssertEqual(events.filter { $0.dose?.type == .basal }.map(\.date), [at(-5)])
    }

    func testAScheduleOfNoLengthBeforeTheRunningTempBasalIsNotReported() {
        records = [11: temp(-10, -9, 5.15, 0.1), 12: schedule(-9, -9)]
        XCTAssertNil(check(status(newest: 12, basal: (.ABSOLUTE_TEMP, at(-9), 5.25))))
        let events = batches().flatMap { $0 }
        XCTAssertEqual(events.map(\.dose?.type), [.tempBasal, .tempBasal])
        XCTAssertEqual(events.last?.date, at(-9))
        XCTAssertEqual(events.last?.dose?.isMutable, true)
    }

    func testAScheduleBetweenTwoTempBasalsIsReported() {
        records = [11: temp(-10, -9, 5.15, 0.1), 12: schedule(-9, -8), 13: temp(-8, -5, 5.25, 0.25)]
        XCTAssertNil(check(status(newest: 13, basal: (.STANDARD, at(-5), 1.2))))
        XCTAssertEqual(batches().flatMap { $0 }.filter { $0.dose?.type == .basal }.map(\.date), [at(-9), at(-5)])
    }

    func testBackOnTheScheduleAfterOneOfNoLengthIsReported() {
        records = [11: temp(-10, -9, 5.15, 0.1), 12: schedule(-9, -9)]
        XCTAssertNil(check(status(newest: 12, basal: (.STANDARD, at(-9), 1.2))))
        let events = batches().flatMap { $0 }
        XCTAssertEqual(events.map(\.dose?.type), [.tempBasal, .basal])
        XCTAssertEqual(events.last?.date, at(-9))
    }

    func testARunningTempBasalIsOneDoseWithItsRecord() {
        XCTAssertNil(check(status(newest: 10, basal: (.ABSOLUTE_TEMP, at(-12), 0.6))))
        let running = batches().last?.last
        XCTAssertEqual(running?.dose?.isMutable, true)
        XCTAssertEqual(running?.dose?.startDate, at(-12))
        XCTAssertEqual(running?.dose?.endDate, at(18))

        phone.state.trust.expectsMarks = true
        records = [11: temp(-12, 1, 0.6, 0.1)]
        XCTAssertNil(check(status(newest: 11, basal: (.STANDARD, at(1), 1))))
        let ended = batches().last?.filter { $0.dose?.type == .tempBasal } ?? []
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(ended.first?.raw, running?.raw)
        XCTAssertEqual(ended.first?.dose?.isMutable, false)
        XCTAssertEqual(ended.first?.dose?.deliveredUnits, 0.1)
        XCTAssertEqual(phone.state.basalDose.type, .basal)
    }

    func testARunningTempBasalKeepsTheLengthTheOtherControllerReported() {
        let theirs = UnfinalizedDose(anothersTempRate: 0.6, startDate: at(-40), endDate: at(80), insulinType: nil,
                                     sharedName: phone.sharedName(.tempBasal, start: at(-40)))
        phone.state.basalDose = theirs
        XCTAssertNil(check(status(newest: 10, basal: (.ABSOLUTE_TEMP, at(-40), 0.6))))
        XCTAssertEqual(batches().last?.last?.dose?.endDate, at(80))
    }

    func testARunningBolusIsAnnouncedAndReportedFromItsRecord() {
        XCTAssertNil(check(status(newest: 10, bolus: (false, 0.4))))
        XCTAssertNotNil(phone.bolusUnderWayEndsAt)
        XCTAssertEqual(batches().flatMap { $0 }.count, 0)

        // Over, and its record not written yet: still waited for.
        phone.settleOthersBolus(status: status(newest: 10, bolus: (true, 1))) { self.records[$0] }
        phone.noteContact(status(newest: 10))
        XCTAssertNotNil(phone.state.trust.othersBolusSeenAt)

        records = [11: .bolus(start: at(-1), requested: 1, delivered: 1)]
        phone.settleOthersBolus(status: status(newest: 11, bolus: (true, 1))) { self.records[$0] }
        XCTAssertEqual(batches().flatMap { $0 }.filter { $0.dose?.type == .bolus }.count, 1)
        XCTAssertNil(phone.bolusUnderWayEndsAt)
        XCTAssertNil(phone.othersDosesMissing)
    }

    private func sync(_ status: SynchronizePacketResponse, full: Bool) {
        StateSyncer.sync(syncResponse: status, state: phone.state, pumpManager: phone, duringReconnect: false, fullSync: full)
    }

    func testThePatchsOwnStatusesKeepTheBolusUnderWay() throws {
        XCTAssertNil(check(status(newest: 10, bolus: (false, 0.4))))
        // Two reads have failed since: the check at the connect is more than a minute old.
        phone.state.trust.othersBolusSeenAt = Date().addingTimeInterval(-70)
        XCTAssertNil(phone.bolusUnderWayEndsAt)
        sync(status(newest: 10, bolus: (false, 1.9)), full: false)
        XCTAssertGreaterThan(try XCTUnwrap(phone.bolusUnderWayEndsAt), Date().addingTimeInterval(50))
        // One that says nothing of a bolus, or says it is over, does not.
        phone.state.trust.othersBolusSeenAt = Date().addingTimeInterval(-70)
        sync(status(newest: 10), full: false)
        sync(status(newest: 10, bolus: (true, 4)), full: false)
        XCTAssertNil(phone.bolusUnderWayEndsAt)
        XCTAssertNotNil(phone.state.trust.othersBolusSeenAt)
    }

    func testAFinishedBolusIsReportedBeforeATotalThatIncludesIt() {
        phone.state.initialReservoir = 100
        phone.state.reservoir = 100
        XCTAssertNil(check(status(newest: 10, bolus: (false, 0.4))))
        let before = phone.state.lastSync
        var over = status(newest: 10, bolus: (true, 4))
        over.reservoir = 96

        // Neither the patch's own status nor one asked for brings the total while the dose is owed.
        for full in [false, true] {
            sync(over, full: full)
            XCTAssertTrue(phone.totalIsAhead(in: over))
            XCTAssertEqual(phone.deliveredUnits?.units, 0)
            XCTAssertEqual(phone.state.lastSync, before)
        }
        XCTAssertEqual(batches().flatMap { $0 }.count, 0)

        // A link lost while its record is read leaves it owed.
        over.storage = StorageData(sequence: 11, patchId: Double(patch))
        phone.settleOthersBolus(status: over) { _ in nil }
        XCTAssertTrue(phone.totalIsAhead(in: over))

        records = [11: .bolus(start: at(-3), requested: 4, delivered: 4)]
        phone.settleOthersBolus(status: over) { self.records[$0] }
        XCTAssertFalse(phone.totalIsAhead(in: over))
        XCTAssertEqual(batches().flatMap { $0 }.filter { $0.dose?.type == .bolus }.map { $0.dose?.deliveredUnits }, [4])
        XCTAssertEqual(phone.deliveredUnits?.units, 0)
        sync(over, full: true)
        XCTAssertEqual(phone.deliveredUnits?.units, 4)
        XCTAssertGreaterThan(phone.state.lastSync, before)
        // Read a second time it is not reported again.
        phone.settleOthersBolus(status: over) { _ in XCTFail("read again"); return nil }
    }

    /// The host stops on a finished bolus that ends in the future.
    func testABolusReadTheMomentItIsOverDoesNotEndLater() throws {
        XCTAssertNil(check(status(newest: 10, bolus: (false, 3.9))))
        // 4 U take 160 s by the estimate; the patch was done after 150.
        records = [11: .bolus(start: at(-2.5), requested: 4, delivered: 4)]
        phone.settleOthersBolus(status: status(newest: 11, bolus: (true, 4))) { self.records[$0] }
        let dose = try XCTUnwrap(batches().flatMap { $0 }.first { $0.dose?.type == .bolus }?.dose)
        XCTAssertEqual(dose.startDate, at(-2.5))
        XCTAssertLessThanOrEqual(dose.endDate, Date())
        XCTAssertGreaterThan(dose.endDate, dose.startDate)
    }

    func testWithNoBolusOfAnothersEveryStatusIsTakenAsBefore() {
        phone.state.initialReservoir = 100
        phone.state.trust = PatchTrust(patchId: phone.state.patchId)
        var now = status(newest: 11, bolus: (true, 1))
        now.reservoir = 99
        XCTAssertFalse(phone.totalIsAhead(in: now))
        sync(now, full: true)
        XCTAssertEqual(phone.deliveredUnits?.units, 1)
    }

    /// A dose the patch never writes a record of does not hold the total back for good.
    func testABolusWithNoRecordIsSaidAfterTheWait() {
        XCTAssertNil(check(status(newest: 10, bolus: (false, 0.4))))
        let over = status(newest: 10, bolus: (true, 4))
        phone.state.trust.othersBolusSeenAt = Date().addingTimeInterval(-MedtrumPumpManager.bolusRecordWait - 1)
        phone.settleOthersBolus(status: over) { self.records[$0] }
        XCTAssertFalse(phone.totalIsAhead(in: over))
        XCTAssertEqual(phone.othersDosesMissing, "a bolus of another controller's has no record")
    }

    func testAnUnreadableRecordIsAskedForTwiceAndSaid() {
        records = [11: .unreadable, 12: .bolus(start: at(-5), requested: 1, delivered: 1)]
        XCTAssertNil(check(status(newest: 12)))
        XCTAssertEqual(reads, [11, 11, 12])
        XCTAssertEqual(phone.othersDosesMissing, "record 11 cannot be read")
        XCTAssertEqual(batches().flatMap { $0 }.count, 1)
        // Said also after a relaunch and after later connects.
        XCTAssertNil(check(status(newest: 12)))
        XCTAssertEqual(MedtrumPumpState(rawValue: phone.state.rawValue).trust.missing, ["record 11 cannot be read"])
    }

    func testALostLinkGoesOnAtTheNextConnect() {
        records = [11: .bolus(start: at(-5), requested: 1, delivered: 1)]
        XCTAssertNotNil(check(status(newest: 12)))
        XCTAssertEqual(batches().flatMap { $0 }.count, 1)
        XCTAssertTrue(phone.state.trust.expectsMarks)

        records = [12: .bolus(start: at(-2), requested: 0.5, delivered: 0.5)]
        reads = []
        XCTAssertNil(check(status(newest: 12)))
        XCTAssertEqual(reads, [12])
        XCTAssertEqual(batches().flatMap { $0 }.count, 2)
        XCTAssertNil(phone.othersDosesMissing)
    }

    func testMoreRecordsThanOneTakeReadsIsSaid() {
        let newest = 10 + MedtrumPumpManager.recordsReadAtTake + 5
        (11 ... newest).forEach { records[$0] = .other }
        XCTAssertNil(check(status(newest: newest)))
        XCTAssertEqual(reads.count, MedtrumPumpManager.recordsReadAtTake)
        XCTAssertEqual(phone.othersDosesMissing, "records 11 to 15: more than one take reads")
    }

    func testAPatchNeverSharedIsNotRead() {
        phone.state.trust = PatchTrust(patchId: phone.state.patchId)
        phone.state.trust.storageSequence = 10
        XCTAssertNil(check(status(newest: 20, basal: (.ABSOLUTE_TEMP, at(-12), 0.6))))
        XCTAssertEqual(reads, [])
        XCTAssertEqual(batches().count, 0)
    }

    // MARK: Packets

    private func parse(_ bytes: [Int], index: Int, patch: UInt64) -> PatchRecord {
        let packet = GetRecordPacket(index: index, patchId: patch)
        packet.totalData = Data(bytes.map { UInt8(bitPattern: Int8($0)) })
        return packet.parseResponse()
    }

    /// The answer of an older patch: no checksum after the body.
    private let older = [35, 99, 7, 1, 0, 0, -86, 28, 2, -1, 38, 105, -77, 57, 56, 0, 30, 0, -85, -85, 62, 18, -34, -84, 62, 18, 6, 0, 69, 0, 6, 0, 69, 0]

    func testTempBasalRecord() {
        guard case let .basal(start, end, type, reason, rate, delivered) = parse(older, index: 30, patch: 56) else { return XCTFail() }
        XCTAssertEqual(start, Date(timeIntervalSince1970: 1_694_631_467))
        XCTAssertEqual(end, Date(timeIntervalSince1970: 1_694_631_774))
        XCTAssertEqual(type, .ABSOLUTE_TEMP)
        XCTAssertEqual(reason, 0)
        XCTAssertEqual(rate, 3.45, accuracy: 0.001)
        XCTAssertEqual(delivered, 0.3, accuracy: 0.001)
        // Another record's number, or another patch's: not the one asked for.
        guard case .unreadable = parse(older, index: 31, patch: 56), case .unreadable = parse(older, index: 30, patch: 57) else { return XCTFail() }
    }

    func testARecordWithAWrongChecksumIsUnreadable() {
        var record = Data(older[6...].map { UInt8(bitPattern: Int8($0)) })
        record[1] = 32
        let sum = UInt64(GetRecordPacket.checksum(record)).toData(length: 4)
        func answer(_ sum: Data) -> PatchRecord {
            let packet = GetRecordPacket(index: 30, patchId: 56)
            packet.totalData = Data(older[..<6].map { UInt8(bitPattern: Int8($0)) }) + record + sum
            return packet.parseResponse()
        }
        guard case .basal = answer(sum) else { return XCTFail() }
        guard case .unreadable = answer(Data([sum[0] ^ 1]) + sum[1...]) else { return XCTFail() }
    }

    func testTheChecksumOfARecordFromAPatch() {
        // An alarm record, as patch 274 sent it (jbr7rr/MedtrumKit#224).
        let record = Data([0xAA, 0x20, 0x03, 0xFF, 0x9E, 0x75, 0xAE, 0xF7, 0x12, 0x01, 0x6B, 0x06, 0x5B, 0xC1, 0x04, 0x00, 0x2C, 0xBE, 0x1B, 0x18,
                           0x08, 0x00, 0xFF, 0xFF, 0xA2, 0x0E, 0xA2, 0x0E])
        XCTAssertEqual(UInt64(GetRecordPacket.checksum(record)).toData(length: 4), Data([0x83, 0x69, 0x3D, 0x2D]))
    }

    func testBolusAnswerGivesThePatchsStart() {
        let packet = SetBolusPacket(bolusAmount: 1)
        packet.totalData = Data([15, 19, 1, 1, 0, 0, 7, 0, 146, 0, 224, 238, 88, 17])
        XCTAssertEqual(packet.parseResponse().startTime, Date.fromMedtrumSeconds(0x1158_EEE0))
        packet.totalData = Data([7, 19, 1, 1, 0, 0])
        XCTAssertNil(packet.parseResponse().startTime)
    }
}

/// Keeps what it is given.
private final class Host {
    private let lock = NSLock()
    private var kept: [[NewPumpEvent]] = []
    var batches: [[NewPumpEvent]] { lock.withLock { kept } }
}

extension Host: PumpManagerDelegate {
    func pumpManager(_: PumpManager, hasNewPumpEvents events: [NewPumpEvent], lastReconciliation _: Date?, replacePendingEvents _: Bool) async throws {
        lock.withLock { kept.append(events) }
    }

    private struct Reservoir: ReservoirValue {
        let startDate: Date
        let unitVolume: Double
    }

    func pumpManager(_: PumpManager, didReadReservoirValue units: Double, at date: Date) async throws
        -> (newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool) {
        (Reservoir(startDate: date, unitVolume: units), nil, true)
    }

    func pumpManagerBLEHeartbeatDidFire(_: PumpManager) async {}
    func pumpManagerMustProvideBLEHeartbeat(_: PumpManager) async -> Bool { false }
    func pumpManagerWantsDeletion(_: PumpManager) async {}
    func pumpManagerPumpWasReplaced(_: PumpManager) async {}
    func pumpManager(_: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents _: Bool) async {}
    func pumpManager(_: PumpManager, didError _: PumpManagerError) async {}
    func pumpManager(_: PumpManager, didAdjustPumpClockBy _: TimeInterval) async {}
    func pumpManagerDidUpdateState(_: PumpManager) async {}
    func pumpManager(_: PumpManager, didRequestBasalRateScheduleChange _: BasalRateSchedule) async throws {}
    func startDateToFilterNewPumpEvents(for _: PumpManager) async -> Date { .distantPast }
    func pumpManager(_: PumpManager, didUpdate _: PumpManagerStatus, oldStatus _: PumpManagerStatus) {}
    var detectedSystemTimeOffset: TimeInterval { 0 }
    var automaticDosingEnabled: Bool { true }
    var automatedTreatmentState: AutomatedTreatmentState? { nil }
    func deviceManager(_: DeviceManager, logEventForDeviceIdentifier _: String?, type _: DeviceLogEntryType, message _: String, completion: ((Error?) -> Void)?) { completion?(nil) }
    func deviceManagerControlDidBecomeReady(_: DeviceManager) async {}
    nonisolated func issueAlert(_: Alert) async {}
    nonisolated func retractAlert(identifier _: Alert.Identifier) async {}
    func doesIssuedAlertExist(identifier _: Alert.Identifier) async throws -> Bool { false }
    func lookupAllUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func lookupAllUnacknowledgedUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func recordRetractedAlert(_: Alert, at _: Date) async throws {}
}
