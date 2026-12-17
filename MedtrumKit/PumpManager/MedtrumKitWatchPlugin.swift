//
//  MedtrumKitWatchPlugin.swift
//  MedtrumKit
//
//  The watch loads this kit at run time, as the phone loads its plugins: this is the
//  MedtrumKit-watchOS bundle's principal class. On the phone the pump manager's PumpManager
//  conformance comes with PumpManagerUI; the watch has no UI kit, so it is declared here.
//

#if os(watchOS)
import Foundation
import LoopKit

@objc(MedtrumKitWatchPlugin)
final class MedtrumKitWatchPlugin: NSObject, PumpManagerPlugin {
    var pumpManagerType: PumpManager.Type? { MedtrumPumpManager.self }
}

extension MedtrumPumpManager: PumpManager {}
#endif
