// Regressions from the first live run: the bar kept the keyboard, and an app without readable controls looked like "no permission".
import ApplicationServices
import Foundation
import Testing
import SkydriveSafety
@testable import SkydriveAppCore
@testable import SkydriveExecutor

private final class Flag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    var value: Bool { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
}

@Suite(.serialized) @MainActor struct FocusFlow {
    nonisolated static let own = InspectedElement(role: "AXOwnWindow", pid: ProcessInfo.processInfo.processIdentifier)
    nonisolated static let field = InspectedElement(role: "AXTextField", title: "Name", pid: 4242)

    @Test func theBarLetsGoOfTheKeyboardBeforeARequestRuns() async throws {
        let released = Flag()
        let h = try ComputerHarness(planner: .local, resolver: { _ in released.value ? Self.field : Self.own }); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        await h.instruction("press cmd+l")
        #expect(h.poster.events.isEmpty, "while the bar has the keyboard, keys are refused")
        h.model.onYieldKeyboard = { released.value = true }
        await h.instruction("press cmd+l")
        #expect(h.poster.events.count == 2, "key down and up")
    }

    @Test func approvingAKeyPressGivesTheKeyboardBackFirst() async throws {
        let barHasKeyboard = Flag()
        let h = try ComputerHarness(planner: .local, resolver: { _ in barHasKeyboard.value ? Self.own : Self.field }); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        #expect(h.model.send("press return"))
        await h.until("asks") { h.model.pendingConfirmation != nil }
        barHasKeyboard.value = true // clicking Allow focused the bar
        h.model.onYieldKeyboard = { barHasKeyboard.value = false }
        h.model.confirmPending()
        await h.until("runs") { h.poster.events.count == 2 }
    }

    @Test func stopRightAfterAllowStillWins() async throws {
        let h = try ComputerHarness(planner: .local, resolver: { _ in usleep(100_000); return Self.field }); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        #expect(h.model.send("press return"))
        await h.until("asks") { h.model.pendingConfirmation != nil }
        h.model.confirmPending()
        h.model.emergencyStop(reason: "test")
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(h.poster.events.isEmpty)
    }

    @Test func anAppWithoutReadableControlsIsStillKnownToBeInFront() async throws {
        let h = try ComputerHarness(planner: .local, resolver: { _ in Self.field }, collector: { ("TextEdit", []) }); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        await h.instruction("open TextEdit then press cmd+n then type \"Hello.\"")
        #expect(h.poster.events.contains { $0.keyCode == 45 && $0.flags.contains(.maskCommand) }, "cmd+n was sent")
        await h.instruction("click New Document")
        let reply = h.model.transcript.last { $0.kind == .assistant }?.text ?? ""
        #expect(reply.contains("TextEdit is in front") && !reply.contains("Screen Recording"), "\(reply)")
    }

    @Test func passwordFieldsAreRefusedEvenWhenFocusCannotBeRead() {
        let rec = RecordingPoster()
        let hidden = ComputerExecutor(poster: rec, ax: SystemAX(secureInput: { true }, readFocus: { nil })).execute(.typeText("x"))
        #expect(!hidden.ok && hidden.error == "refused: password field" && rec.events.isEmpty)
        #expect(ComputerExecutor(poster: rec, ax: SystemAX(secureInput: { false }, readFocus: { nil })).execute(.typeText("x")).ok)
    }
}
