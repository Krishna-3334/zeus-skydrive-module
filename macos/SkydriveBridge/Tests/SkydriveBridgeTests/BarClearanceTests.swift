// The bar is left out of the AI's screenshots, so a click could land on it and be refused.
import AppKit
import Testing
import SkydriveCapture
import SkydriveProtocol
@testable import SkydriveApp
@testable import SkydriveAppCore
@testable import SkydriveSafety

private final class CoveredPage: TargetInspector, @unchecked Sendable {
    private let lock = NSLock(); private var covered = true
    func uncover() { lock.withLock { covered = false } }
    func element(atScreenPoint x: Double, _ y: Double) -> InspectedElement? {
        lock.withLock { covered } ? InspectedElement(role: "AXOwnWindow", pid: ProcessInfo.processInfo.processIdentifier)
            : InspectedElement(role: "AXTextField", title: "Search", pid: 4242)
    }
    func focusedElement() -> InspectedElement? { nil }
}

@Suite @MainActor struct BarClearanceTests {
    static let vf = NSRect(x: 0, y: 0, width: 1440, height: 870)
    static func bar(_ x: CGFloat) -> NSRect { NSRect(x: x, y: 720, width: 440, height: 150) }

    static func click() throws -> (ActionProposal, FrameMappingStore) {
        let frames = FrameMappingStore()
        frames.record("f", FrameMapping(shotW: 1280, shotH: 800, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)))
        let e = Envelope(type: "action.propose", session: "s", data: [
            "action_id": .string("a"), "type": .string("click"), "frame_id": .string("f"),
            "params": .object(["x": .number(640), "y": .number(100), "target_label": .string("Search bar")]),
            "risk": .object(["level": .string("low"), "requires_confirmation": .bool(false)]),
            "expires_at": .number(Double(Envelope.nowMs() + 60_000))])
        return (try #require(ActionProposal(e)), frames)
    }
    static func decide(_ p: ActionProposal, _ t: InspectedElement?) -> GateDecision {
        var gate = ActionGate()
        return gate.evaluate(p, currentSession: "s", state: .active, nowMs: Envelope.nowMs(), target: t)
    }

    @Test func aCoveredSearchBoxIsClickedOnceTheBarMovesAside() async throws {
        let (p, frames) = try Self.click()
        let page = CoveredPage(), clearance = BarClearance(timeout: .seconds(5))
        clearance.move = { _ in page.uncover(); return true }
        let resolve = AppModel.liveTargetResolver(inspector: page, frames: frames, clearance: clearance)
        let target = await Task.detached { resolve(p) }.value
        #expect(Self.decide(p, target) == .allow)
    }

    @Test func aBarThatCannotMoveIsStillNeverClicked() async throws {
        let (p, frames) = try Self.click()
        let clearance = BarClearance(); clearance.move = { _ in false }
        let resolve = AppModel.liveTargetResolver(inspector: CoveredPage(), frames: frames, clearance: clearance)
        let target = await Task.detached { resolve(p) }.value
        #expect(Self.decide(p, target) == .reject("Skydrive never operates its own windows"))
    }

    @Test func aBusyMainThreadCannotDeadlock() {
        let clearance = BarClearance(timeout: .milliseconds(50)); clearance.move = { _ in true }
        let q = DispatchQueue(label: "clearance-test")
        #expect(q.sync { () -> Bool in
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { _ = clearance.clear([.zero]); done.signal() }
            return done.wait(timeout: .now() + 5) == .success
        })
    }

    @Test func theBarGoesWhereItCoversNothing() {
        let f = ControlBarController.clearAnchor
        #expect(f(Self.bar(500), [NSPoint(x: 700, y: 800)], Self.vf) == .right)
        #expect(f(Self.bar(992), [NSPoint(x: 1200, y: 800)], Self.vf) == .left)
        #expect(f(Self.bar(500), [NSPoint(x: 700, y: 300)], Self.vf) == nil, "below the bar: nothing to do")
        #expect(f(Self.bar(500), [NSPoint(x: 700, y: 800), NSPoint(x: 1200, y: 300)], Self.vf) == .left, "both ends of a drag")
        #expect(f(Self.bar(30), [NSPoint(x: 250, y: 800)], NSRect(x: 0, y: 0, width: 500, height: 870)) == nil, "no room")
    }

    @Test func setupAsksForWhatIsMissingAndRespectsNoToVoice() {
        #expect(!AppPermission.needsSetup { _ in .granted })
        #expect(AppPermission.needsSetup { $0 == .screen ? .denied : .granted })
        #expect(AppPermission.needsSetup { $0 == .control ? .denied : .granted })
        #expect(!AppPermission.needsSetup { $0 == .microphone ? .notAsked : .granted })
        #expect(!AppPermission.needsSetup { $0.required ? .granted : .denied })
    }
}
