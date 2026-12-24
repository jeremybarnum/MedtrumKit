//
//  MedtrumPumpManager+OthersDoses.swift
//  MedtrumKit
//
//  The doses another controller gave, read from the patch's own history and reported to the host.
//
//  The patch writes a numbered record as a bolus or a basal segment ends, whoever commanded it. When
//  this controller takes the patch again it reads the records written since it last knew it, and
//  reports their doses before it takes the status whose delivered total includes them. What still runs
//  has no record yet. A temp basal is reported from the status, which says when it began. Of a bolus the
//  status says only how much it has given, not when it began, so it has no name both controllers know:
//  it is said to be under way (`bolusUnderWayEndsAt`) and reported once its record is there. Between its
//  end and that report no status's delivered total is taken: it would include a dose the host has not got.
//

import Foundation
import LoopKit

private let log = MedtrumLogger(category: "OthersDoses")

// MARK: - One name per dose

/// On a patch two controllers share, a dose is named by the patch: its id, the kind, and when the patch
/// started it, by its own clock. The controller that commands a dose gets that start in the patch's
/// answer; the other reads the same start in the record. So both report it under one name, and the
/// host stores it once.
extension MedtrumPumpManager {
    func sharedName(_ type: DoseType, start: Date) -> String {
        // Records and statuses carry the low two bytes of the patch id.
        String(format: "%@ patch-%04llx %lld", type.rawValue, state.patchId.toUInt64() & 0xFFFF,
               Int64(start.timeIntervalSince1970 - baseUnix))
    }

    /// The name a dose of the patch's history was or would be reported under.
    private func name(_ type: DoseType, start: Date) -> String {
        state.trust.clockNamed.last { $0.type == type && $0.start == start }?.name ?? sharedName(type, start: start)
    }

    /// Names a dose this controller has just commanded. On a patch never shared it keeps the name it
    /// always had, by this device's clock, remembered in case the patch is shared before its record is read.
    func nameOwnDose(_ dose: UnfinalizedDose, patchStart: Date?) {
        guard let patchStart else {
            if state.trust.shared { log.warning("[history] the patch gave no start time for a \(dose.type.rawValue): another controller cannot recognize it") }
            return
        }
        if state.trust.shared {
            dose.sharedName = sharedName(dose.type, start: patchStart)
        } else {
            state.trust.clockNamed.append(.init(type: dose.type, start: patchStart, name: NewPumpEvent.clockName(of: dose.toDoseEntry(isMutable: true))))
            state.trust.clockNamed = state.trust.clockNamed.suffix(8)
        }
    }
}

// MARK: - Reading them

extension MedtrumPumpManager {
    /// The most records read at one take. Past it the oldest are left out, and said to be.
    static let recordsReadAtTake = 300
    /// How long after a bolus of another controller's was last seen running its record is waited for.
    static let bolusRecordWait: TimeInterval = 600

    /// What of the other controllers' doses on this patch could not be read, for good; nil when nothing.
    /// The delivered total still includes them.
    public var othersDosesMissing: String? { state.trust.missing.isEmpty ? nil : state.trust.missing.joined(separator: "; ") }

    private func noteMissing(_ what: String) {
        state.trust.missing.append(what)
        log.warning("[history] not complete: \(what)")
    }

    /// Reports the doses in the records after the last one accounted for, and what `status` shows running.
    /// `record` reads one: nil when the link is gone. False then: what was read is reported, and the next
    /// connect goes on from there.
    func takeOthersDoses(status: SynchronizePacketResponse, newest: Int, record: (Int) -> PatchRecord?) -> Bool {
        guard let seen = state.trust.storageSequence else {
            noteMissing("this controller does not know where its own part of the patch's history ends")
            state.trust.storageSequence = newest
            takeRunningDoses(from: status, after: [], lastTempEnd: nil)
            return true
        }
        let first = max(seen + 1, newest - Self.recordsReadAtTake + 1)
        if first > seen + 1 { noteMissing("records \(seen + 1) to \(first - 1): more than one take reads") }
        var events: [NewPumpEvent] = []
        var lastTempEnd: Date?
        var linkHeld = true

        for index in stride(from: first, through: newest, by: 1) {
            var answer = record(index)
            // Garbled on the way, or not a record: asked for once more.
            if case .unreadable? = answer { answer = record(index) }
            guard let answer else {
                linkHeld = false
                break
            }
            state.trust.storageSequence = index
            switch answer {
            case let .bolus(start, requested, delivered) where requested > 0:
                let begin = hostDate(start)
                // It is over, so it does not end later than now: a record read at once can be ahead of the estimate.
                let end = max(begin, min(Date.now, begin.addingTimeInterval(estimatedDuration(toBolus: delivered))))
                let dose = DoseEntry(type: .bolus, startDate: begin, endDate: end,
                                     value: requested.rounded(toPlaces: 2), unit: .units, doseId: nil,
                                     deliveredUnits: delivered.rounded(toPlaces: 2), insulinType: state.insulinType)
                events.append(.bolus(dose: dose, name: name(.bolus, start: start)))
                state.trust.othersBolusSeenAt = nil
            case let .basal(start, end, type, _, rate, delivered) where type.isTempBasal():
                guard end > start else { break }
                let dose = DoseEntry(type: .tempBasal, startDate: hostDate(start), endDate: hostDate(end),
                                     value: rate.rounded(toPlaces: 2), unit: .unitsPerHour, doseId: nil,
                                     deliveredUnits: delivered.rounded(toPlaces: 2), insulinType: state.insulinType)
                events.append(.tempBasal(dose: dose, name: name(.tempBasal, start: start)))
                lastTempEnd = end
            case let .basal(start, end, type, _, _, _) where lastTempEnd != nil && end > start && !type.isSuspendedByPump():
                // Back to the schedule: says where the temp basal before it ended, to a host that holds a
                // copy of it with its full length. Not one of no length, between a temp basal cancelled and
                // the next one set: the host takes a basal at the second a temp basal starts as that one's end.
                events.append(scheduledBasal(from: start))
                lastTempEnd = nil
            case .unreadable:
                noteMissing("record \(index) cannot be read")
            default:
                break
            }
        }

        log.info("[history] records \(first) to \(state.trust.storageSequence ?? seen) of \(newest): \(events.filter { $0.type == .bolus }.count) boluses, \(events.filter { $0.type == .tempBasal }.count) temp basals")
        if !linkHeld { log.warning("[history] the link went down: the next connect reads on from there") }

        if linkHeld {
            takeRunningDoses(from: status, after: events, lastTempEnd: lastTempEnd)
        } else {
            endReportedBasal(in: events)
            emitPumpEvents(events)
        }
        return linkHeld
    }

    /// The end of a take: the doses read, with what the patch is giving now. Every dose the host holds
    /// as still running is replaced by this report, so each is in it, finished or running.
    private func takeRunningDoses(from status: SynchronizePacketResponse, after finished: [NewPumpEvent], lastTempEnd: Date?) {
        var events = finished
        if let basal = status.basal {
            let running = basal.type.isTempBasal() ? name(.tempBasal, start: basal.startTime) : nil
            let known = state.basalDose.type == .tempBasal ? NewPumpEvent.name(of: state.basalDose) : nil
            if let known, known != running, !events.contains(where: { $0.raw == Data(known.utf8) }) {
                // It ended, and its record was not read: where the next rate known began.
                let next = events.filter { $0.type != .bolus && $0.date > state.basalDose.startDate }.map(\.date).min()
                events.insert(contentsOf: finalizedTempBasal(endedAt: next ?? hostDate(basal.startTime)), at: 0)
            }
            if let running {
                if known != running {
                    // The status does not say how long it was set for. Loop sets half hours.
                    let start = hostDate(basal.startTime)
                    let halfHours = (max(0, Date.now.timeIntervalSince(start)) / 1800).rounded(.down) + 1
                    state.basalDose = UnfinalizedDose(anothersTempRate: basal.rate, startDate: start,
                                                      endDate: start.addingTimeInterval(halfHours * 1800),
                                                      insulinType: state.insulinType, sharedName: running)
                }
                events.append(.tempBasal(dose: state.basalDose.toDoseEntry(isMutable: true), name: running))
            } else if !basal.type.isSuspendedByPump(), known != nil || lastTempEnd != nil {
                let start = lastTempEnd ?? basal.startTime
                state.basalDose = UnfinalizedDose(basalRate: state.currentBaseBasalRate, insulinType: state.insulinType, startDate: hostDate(start))
                events.append(scheduledBasal(from: start))
            } else {
                endReportedBasal(in: events)
            }
        }
        if let bolus = status.bolus, !bolus.completed, state.bolusDose == nil {
            state.trust.othersBolusSeenAt = Date.now
            log.info("[history] a bolus of another controller's is being given, \(bolus.delivered) U so far: reported once its record is there")
        }
        guard !events.isEmpty else { return }
        emitPumpEvents(events)
        notifyStateDidChange()
    }

    /// The temp basal this controller held as running has been reported finished.
    private func endReportedBasal(in events: [NewPumpEvent]) {
        guard state.basalDose.type == .tempBasal, let end = events.first(where: { $0.raw == Data(NewPumpEvent.name(of: state.basalDose).utf8) })?.dose?.endDate else { return }
        state.basalDose = UnfinalizedDose(basalRate: state.currentBaseBasalRate, insulinType: state.insulinType, startDate: end)
    }

    private func scheduledBasal(from start: Date) -> NewPumpEvent {
        .basal(dose: DoseEntry(type: .basal, startDate: hostDate(start), value: state.currentBaseBasalRate,
                               unit: .unitsPerHour, doseId: nil, insulinType: state.insulinType))
    }

    /// Whether `status` shows another controller's bolus, seen running at the take, still running.
    func othersBolusRuns(in status: SynchronizePacketResponse) -> Bool {
        state.trust.othersBolusSeenAt != nil && state.bolusDose == nil && status.bolus?.completed == false
    }

    /// Whether the delivered total of `status` may include a bolus of another controller's that is over
    /// and not reported yet.
    func totalIsAhead(in status: SynchronizePacketResponse) -> Bool {
        state.trust.othersBolusSeenAt != nil && !othersBolusRuns(in: status)
    }

    /// Another controller's bolus, seen running at the take: once it is over its record is read. Called
    /// with each status read, on the link it came over and before the status is taken.
    func settleOthersBolus(status: SynchronizePacketResponse, record: (Int) -> PatchRecord?) {
        // The host's read and the patch's own prompt can come together: the second finds it done.
        othersBolusLock.lock()
        defer { othersBolusLock.unlock() }
        guard totalIsAhead(in: status), !status.invalidPayload, let seenAt = state.trust.othersBolusSeenAt else { return }
        guard let newest = status.storage.map({ Int($0.sequence) }), takeOthersDoses(status: status, newest: newest, record: record),
              state.trust.othersBolusSeenAt != nil, Date.now.timeIntervalSince(seenAt) > Self.bolusRecordWait else { return }
        state.trust.othersBolusSeenAt = nil
        noteMissing("a bolus of another controller's has no record")
    }

    /// A time of the patch's clock on this device's. They are set alike at activation; a drift is taken off.
    func hostDate(_ patchTime: Date) -> Date {
        let ahead = state.pumpTime.timeIntervalSince(state.pumpTimeSyncedAt)
        return abs(ahead) < 2 ? patchTime : patchTime.addingTimeInterval(-ahead)
    }

    /// One record over the link, as the reads above take it: nil when the link gave no answer.
    static func patchRecord(from result: MedtrumWriteResult<Any>) -> PatchRecord? {
        switch result {
        case let .success(data):
            return data as? PatchRecord ?? .unreadable
        case .failure(error: .invalidResponse), .failure(error: .invalidData):
            return .unreadable
        case .failure:
            return nil
        }
    }
}
