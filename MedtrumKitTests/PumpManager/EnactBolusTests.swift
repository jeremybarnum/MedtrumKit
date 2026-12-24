import LoopKit
@testable import MedtrumKit
import XCTest

private final class FakeBluetoothManager: BluetoothManager {
    var pendingConnects: [(MedtrumConnectError?) -> Void] = []
    var writeResults: [MedtrumWriteResult<Any>] = []
    var writes = 0

    override func ensureConnected(_ completion: @escaping (MedtrumConnectError?) -> Void) {
        DispatchQueue.main.async { self.pendingConnects.append(completion) }
    }

    override func write(_: any MedtrumBasePacketProtocol) -> MedtrumWriteResult<Any> {
        writes += 1
        return writeResults.isEmpty ? .success(data: ()) : writeResults.removeFirst()
    }
}

final class EnactBolusTests: XCTestCase {
    private var pumpManager: MedtrumPumpManager!
    private var bluetooth: FakeBluetoothManager!

    override func setUp() {
        let state = MedtrumPumpState(nil)
        state.pumpState = .active
        state.patchSessionEnded = false
        bluetooth = FakeBluetoothManager(knownPeripheralIdentifier: nil, restoresState: false)
        pumpManager = MedtrumPumpManager(state: state, bluetooth: bluetooth)
    }

    private func waitForConnects(_ count: Int) {
        let predicate = NSPredicate { _, _ in self.bluetooth.pendingConnects.count == count }
        wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: 2)
    }

    // tomacs, jbr7rr/MedtrumKit#216: a remote bolus and an SMB in the same second
    func testSecondBolusWhileFirstIsBeingSentIsRejectedAndFirstIsKept() {
        let first = expectation(description: "first bolus")
        pumpManager.enactBolus(doseId: UUID(), units: 2.8, activationType: .manualNoRecommendation) { error in
            XCTAssertNil(error)
            first.fulfill()
        }

        let second = expectation(description: "second bolus")
        pumpManager.enactBolus(doseId: UUID(), units: 0.3, activationType: .automatic) { error in
            guard case let .deviceState(deviceError)? = error,
                  case .isBolussing? = deviceError as? MedtrumConnectError
            else {
                return XCTFail("Expected isBolussing, got \(String(describing: error))")
            }
            second.fulfill()
        }
        wait(for: [second], timeout: 1)

        waitForConnects(1)
        DispatchQueue.global().async { self.bluetooth.pendingConnects[0](nil) }
        wait(for: [first], timeout: 2)

        XCTAssertEqual(bluetooth.writes, 1)
        XCTAssertEqual(pumpManager.state.bolusDose?.value, 2.8)
        XCTAssertEqual(pumpManager.state.bolusState, .inProgress)
    }

    func testFailedBolusReleasesTheClaimWithoutRecordingADose() {
        bluetooth.writeResults = [.failure(error: .invalidResponse(code: 8))]
        let failed = expectation(description: "failed bolus")
        pumpManager.enactBolus(doseId: UUID(), units: 1, activationType: .manualNoRecommendation) { error in
            XCTAssertNotNil(error)
            failed.fulfill()
        }
        waitForConnects(1)
        DispatchQueue.global().async { self.bluetooth.pendingConnects[0](nil) }
        wait(for: [failed], timeout: 2)
        XCTAssertNil(pumpManager.state.bolusDose)

        let retried = expectation(description: "retried bolus")
        pumpManager.enactBolus(doseId: UUID(), units: 1, activationType: .manualNoRecommendation) { error in
            XCTAssertNil(error)
            retried.fulfill()
        }
        waitForConnects(2)
        DispatchQueue.global().async { self.bluetooth.pendingConnects[1](nil) }
        wait(for: [retried], timeout: 2)
        XCTAssertEqual(pumpManager.state.bolusDose?.value, 1)
    }
}

/// The delivered total carries the date of the status it came with, whatever is commanded since.
final class DeliveredTotalDateTests: XCTestCase {
    private var pumpManager: MedtrumPumpManager!
    private var bluetooth: FakeBluetoothManager!

    override func setUp() {
        let state = MedtrumPumpState(nil)
        state.pumpState = .active
        state.patchSessionEnded = false
        state.patchId = UInt64(146).toData(length: 4)
        state.pumpSN = Data([1, 2, 3, 4])
        state.initialReservoir = 100
        bluetooth = FakeBluetoothManager(knownPeripheralIdentifier: nil, restoresState: false)
        pumpManager = MedtrumPumpManager(state: state, bluetooth: bluetooth)
    }

    private func status(reservoir: Double?) -> SynchronizePacketResponse {
        var status = SynchronizePacketResponse(state: .active, activeAlarms: [])
        status.reservoir = reservoir
        return status
    }

    private func take(_ reservoir: Double, full: Bool = true) {
        StateSyncer.sync(syncResponse: status(reservoir: reservoir), state: pumpManager.state, pumpManager: pumpManager,
                         duringReconnect: false, fullSync: full)
    }

    /// Answers the connect the driver asks for next.
    private func connect() {
        let asked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !self.bluetooth.pendingConnects.isEmpty }, object: nil)
        wait(for: [asked], timeout: 2)
        let answer = bluetooth.pendingConnects.removeFirst()
        DispatchQueue.global().async { answer(nil) }
    }

    private func refresh() -> Bool? {
        let done = expectation(description: "read")
        var read: Bool?
        Task {
            read = await pumpManager.refreshDeliveredUnits()
            done.fulfill()
        }
        connect()
        wait(for: [done], timeout: 2)
        return read
    }

    func testACommandDoesNotMakeTheTotalNewer() throws {
        take(98)
        let total = try XCTUnwrap(pumpManager.deliveredUnits)
        XCTAssertEqual(total.units, 2)

        let set = expectation(description: "temp basal")
        pumpManager.enactTempBasal(doseId: nil, unitsPerHour: 1, duration: .minutes(30), automatic: true) { error in
            XCTAssertNil(error)
            set.fulfill()
        }
        connect()
        wait(for: [set], timeout: 2)

        XCTAssertGreaterThan(pumpManager.state.lastSync, total.at)
        XCTAssertEqual(pumpManager.deliveredUnits?.units, 2)
        XCTAssertEqual(pumpManager.deliveredUnits?.at, total.at)
    }

    func testAReadIsNewsOnlyWithATotal() throws {
        take(98)
        let first = try XCTUnwrap(pumpManager.deliveredUnits?.at)
        bluetooth.writeResults = [.success(data: status(reservoir: nil))]
        XCTAssertEqual(refresh(), false)
        XCTAssertEqual(pumpManager.deliveredUnits?.at, first)

        bluetooth.writeResults = [.success(data: status(reservoir: 97))]
        XCTAssertEqual(refresh(), true)
        XCTAssertEqual(pumpManager.deliveredUnits?.units, 3)
        XCTAssertGreaterThan(try XCTUnwrap(pumpManager.deliveredUnits?.at), first)
    }

    /// The patch's own statuses bring totals too, also ones that say the same as before.
    func testEveryTotalTheStatusBringsIsDated() throws {
        take(98)
        let first = try XCTUnwrap(pumpManager.deliveredUnits?.at)
        take(98, full: false)
        let second = try XCTUnwrap(pumpManager.deliveredUnits?.at)
        XCTAssertGreaterThan(second, first)
    }

    func testTheDateGoesWithTheTotal() async throws {
        take(98)
        let read = try XCTUnwrap(pumpManager.deliveredUnits?.at)
        pumpManager.state.lastSync = read.addingTimeInterval(60)

        // Over a relaunch, and to the other controller.
        for raw in [pumpManager.state.rawValue, pumpManager.state.shared] {
            let copy = MedtrumPumpManager(state: MedtrumPumpState(rawValue: raw),
                                          bluetooth: FakeBluetoothManager(knownPeripheralIdentifier: nil, restoresState: false))
            XCTAssertEqual(copy.deliveredUnits?.at, read)
        }

        // And back, in its report.
        let lender = MedtrumPumpManager(state: MedtrumPumpState(rawValue: pumpManager.state.rawValue),
                                        bluetooth: FakeBluetoothManager(knownPeripheralIdentifier: nil, restoresState: false))
        lender.state.controlReleased = true
        take(95)
        let later = try XCTUnwrap(pumpManager.deliveredUnits?.at)
        pumpManager.state.lastSync = later.addingTimeInterval(60)
        await lender.syncDeviceState(from: pumpManager.exportStateReport())
        XCTAssertEqual(lender.deliveredUnits?.units, 5)
        XCTAssertEqual(lender.deliveredUnits?.at, later)
    }
}
