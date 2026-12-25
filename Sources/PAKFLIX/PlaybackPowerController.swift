import Foundation
import IOKit.pwr_mgt

@MainActor
final class PlaybackPowerController {
    typealias Acquire = () -> (IOReturn, IOPMAssertionID)
    private var assertion: IOPMAssertionID?
    private let acquire: Acquire
    private let relinquish: @Sendable (IOPMAssertionID) -> IOReturn
    private(set) var error: String?
    private(set) var transitionReason = "Not started"
    var isHoldingAssertion: Bool { assertion != nil }
    init(acquire: @escaping Acquire = {
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn), "PAKFLIX video playback" as CFString, &id)
        return (result,id)
    }, release: @escaping @Sendable (IOPMAssertionID) -> IOReturn = { IOPMAssertionRelease($0) }) {
        self.acquire = acquire; self.relinquish = release
    }
    func update(playing: Bool, reason: String = "Playback state") {
        if !playing { release(reason: reason); return }
        guard assertion == nil else { return }
        let (result,id) = acquire()
        if result == kIOReturnSuccess { assertion = id; error = nil; transitionReason = "Acquired: " + reason }
        else { error = "Display sleep prevention unavailable (\(result))."; transitionReason = "Acquisition failed: " + reason }
    }
    func release(reason: String = "Stopped") {
        guard let id = assertion else { return }
        let result = relinquish(id)
        if result == kIOReturnSuccess { assertion = nil; error = nil; transitionReason = "Released: " + reason }
        else { error = "Display sleep assertion release failed (\(result))." }
    }
    /// Read-only OS inspection restricted to this process and this assertion name.
    static func processAssertionCount() -> Int? {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess, let raw else { return nil }
        let all = raw.takeRetainedValue() as NSDictionary
        let entries = all[NSNumber(value: getpid())] as? [[String:Any]] ?? []
        return entries.filter { $0[kIOPMAssertionNameKey] as? String == "PAKFLIX video playback" }.count
    }
    deinit { if let assertion { _ = relinquish(assertion) } }
}
