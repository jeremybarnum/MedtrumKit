import CoreBluetooth
@testable import MedtrumKit
import XCTest

private final class CountingBluetoothManager: BluetoothManager {
    private let lock = NSLock()
    private var taken = 0
    private var reports = 0
    var timesTaken: Int { lock.withLock { taken } }
    var stateReports: Int { lock.withLock { reports } }

    override func centralTaken() {
        lock.withLock { taken += 1 }
        super.centralTaken()
    }

    override func centralManagerDidUpdateState(_ central: CBCentralManager) {
        lock.withLock { reports += 1 }
        super.centralManagerDidUpdateState(central)
    }
}

final class MedtrumCentralTests: XCTestCase {
    /// On the watch a driver is built for each loan of the patch. A second central made with the app's
    /// restore identifier would never power on, so a newer driver has to use the central the older one
    /// made. (No restore identifier here: a test bundle has no app to restore into.)
    func testANewerDriverUsesTheOlderDriversCentral() {
        let central = MedtrumCentral(restoreIdentifier: nil)
        let older = CountingBluetoothManager(knownPeripheralIdentifier: nil, central: central)
        let newer = CountingBluetoothManager(knownPeripheralIdentifier: nil, central: central)
        central.queue.sync {}

        XCTAssertTrue(older.manager === newer.manager, "both drivers use one central")
        XCTAssertEqual(older.timesTaken, 1, "the older driver is told a newer one has the central")
        XCTAssertEqual(newer.timesTaken, 0)
        XCTAssertGreaterThanOrEqual(newer.stateReports, 1, "the newer driver gets the central's state")
    }
}
