// Approval-gate rules for consequential actions in the DEFAULT mode, and the re-check after the user presses Allow.
// Pure logic plus the scripted brain (not AI); recorded input only, nothing reaches the OS.
import Testing
import Foundation
import CoreGraphics
@testable import SkydriveProtocol
@testable import SkydriveSafety
@testable import SkydriveAppCore

private let editor = InspectedElement(role: "AXTextArea", bundleID: "com.apple.TextEdit")
private let chat = InspectedElement(role: "AXTextArea", label: "Message to Alex", bundleID: "com.tinyspeck.slackmacgap")
private let shell = InspectedElement(role: "AXTextArea", label: "shell", bundleID: "com.apple.Terminal")
private let addressBar = InspectedElement(role: "AXTextField", label: "Address and search bar", bundleID: "com.google.Chrome")

private func decide(_ type: String, _ params: [String: JSONValue], _ target: InspectedElement?, mode: SafetyMode = .routineAutonomous) -> GateDecision {
    var g = ActionGate(mode: mode)
    return g.evaluate(proposal(type, params), currentSession: "sess0001", state: .active, nowMs: Envelope.nowMs(), target: target)
}
private func keys(_ k: String...) -> [String: JSONValue] { ["keys": .array(k.map { .string($0) })] }
private func asks(_ d: GateDecision) -> Bool { if case .needsConfirmation = d { return true }; return false }
private func rejects(_ d: GateDecision) -> Bool { if case .reject = d { return true }; return false }
private let at: [String: JSONValue] = ["x": .number(5), "y": .number(5)]

@Suite struct GateHardening {
    @Test func returnThatMaySendAsks() {
        #expect(asks(decide("key_press", keys("return"), chat)), "Return in a chat box sends the message")
        #expect(asks(decide("key_press", keys("enter"), chat)), "enter is the same key")
        #expect(asks(decide("key_press", keys("return"), nil)), "unverifiable focus")
        #expect(asks(decide("type_text", ["text": .string("hi\n")], chat)), "a typed line break is a Return")
        #expect(asks(decide("type_text", ["text": .string("hi\n")], nil)))
    }

    @Test func returnInSearchFieldsAndEditorsStaysAutomatic() {
        #expect(decide("key_press", keys("return"), addressBar) == .allow)
        #expect(decide("key_press", keys("return"), InspectedElement(role: "AXTextField", subrole: "AXSearchField")) == .allow)
        #expect(decide("type_text", ["text": .string("a\nb")], editor) == .allow)
        #expect(asks(decide("key_press", keys("return"), InspectedElement(role: "AXTextField", label: "Email address"))), "not an address bar")
    }

    @Test func anythingThatRunsInATerminalAsks() {
        #expect(asks(decide("key_press", keys("return"), shell)))
        #expect(asks(decide("type_text", ["text": .string("ls\n")], shell)))
        #expect(asks(decide("key_press", keys("cmd", "v"), shell)), "a paste can contain line breaks")
        #expect(decide("key_press", keys("cmd", "v"), editor) == .allow)
    }

    @Test func deletingAsksUnlessEditingText() {
        let row = InspectedElement(role: "AXTable", bundleID: "com.apple.mail")
        #expect(asks(decide("key_press", keys("backspace"), row)), "deletes the selected message")
        #expect(asks(decide("key_press", keys("delete"), nil)))
        #expect(decide("key_press", keys("backspace"), editor) == .allow)
        #expect(asks(decide("key_press", keys("command", "backspace"), editor)), "key aliases count")
    }

    @Test func otherConsequentialChordsAsk() {
        #expect(asks(decide("key_press", keys("cmd", "shift", "d"), InspectedElement(role: "AXWebArea", bundleID: "com.apple.mail"))), "Mail: send")
        #expect(asks(decide("key_press", keys("cmd", "shift", "q"), editor)), "logs out")
        #expect(asks(decide("key_press", keys("space"), InspectedElement(role: "AXButton", title: "Delete"))), "space presses the focused button")
        #expect(decide("key_press", keys("cmd", "t"), nil) == .allow)
    }

    @Test func clickNobodyCanNameAsks() {
        #expect(asks(decide("click", at, nil)))
        #expect(asks(decide("click", at, InspectedElement(role: "AXGroup"))))
        #expect(decide("click", at, InspectedElement(role: "AXButton", title: "Bold")) == .allow)
    }

    @Test func neverOperatesItsOwnWindows() {
        let own = InspectedElement(role: "AXButton", title: "Bold", pid: ProcessInfo.processInfo.processIdentifier)
        for t in ["click", "double_click", "right_click", "drag"] { #expect(rejects(decide(t, at, own)), "\(t) on Skydrive's own Allow button or Settings") }
        #expect(rejects(decide("type_text", ["text": .string("x")], own)))
        #expect(rejects(decide("key_press", keys("space"), own)))
    }

    @Test func urlsThatCarryDataAsk() {
        #expect(decide("open_url", ["url": .string("https://www.google.com/search?q=weather")], nil) == .allow)
        #expect(asks(decide("open_url", ["url": .string("https://x.example/?d=" + String(repeating: "a", count: 300))], nil)))
        #expect(asks(decide("open_url", ["url": .string("https://user:pw@x.example/")], nil)))
    }
}

/// The element under the click can be swapped while the approval card is up.
private final class Target: @unchecked Sendable {
    private let lock = NSLock(); private var v: InspectedElement?
    init(_ v: InspectedElement?) { self.v = v }
    var value: InspectedElement? { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
}

@Suite(.serialized) @MainActor struct ApprovalRecheck {
    @Test func changedTargetAfterApprovalIsNotClicked() async throws {
        let t = Target(InspectedElement(role: "AXButton", title: "Send", pid: 4242))
        let h = try ComputerHarness(resolver: { _ in t.value }); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active(); await h.until("frames") { h.model.framesSent > 0 }
        #expect(h.model.send("[propose] click send"))
        await h.until("confirmation card") { h.model.pendingConfirmation != nil }
        t.value = InspectedElement(role: "AXButton", title: "Delete everything", pid: 4242)
        h.model.confirmPending()
        await h.until("done") { h.summary != nil }
        #expect(h.summary == "fixture finished; client reported denied")
        #expect(h.poster.events.isEmpty, "approval was for a different element")
    }

    @Test func unchangedTargetIsClickedAfterApproval() async throws {
        let t = Target(InspectedElement(role: "AXButton", title: "Send", pid: 4242))
        let h = try ComputerHarness(resolver: { _ in t.value }); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active(); await h.until("frames") { h.model.framesSent > 0 }
        #expect(h.model.send("[propose] click send"))
        await h.until("confirmation card") { h.model.pendingConfirmation != nil }
        h.model.confirmPending()
        await h.until("done") { h.summary != nil }
        #expect(h.poster.events.map(\.type) == [.leftMouseDown, .leftMouseUp])
    }
}

@Suite(.serialized) @MainActor struct LocalPlanner {
    @Test func worksWithNoAIAndNoKey() async throws {
        let h = try ComputerHarness(planner: .local); defer { h.cleanup() }
        h.model.executionEnabled = true
        h.model.confirmationTimeout = 0.3
        await h.active()
        #expect(h.model.brainInfo?.planner == "local"); #expect(!h.model.isRealAI)
        await h.instruction("open Notes")
        #expect(h.opener.opened == ["Notes"])
        await h.instruction("open Terminal and then press return")
        // the first step needed approval (high-impact app) and nobody answered: nothing after it may run
        #expect(h.opener.opened == ["Notes"]); #expect(h.poster.events.isEmpty)
    }

    @Test func onlyLocalModelsGetSmallerPictures() {
        #expect(AppModel.captureEdge(planner: "vision:ollama:qwen3.5:2b") == 768)
        #expect(AppModel.captureEdge(planner: "vision:gemini:x") == 1280); #expect(AppModel.captureEdge(planner: nil) == 1280)
    }

    @Test func isTheDefaultForNewInstalls() {
        let d = UserDefaults(suiteName: "skydrive-test-\(UUID().uuidString)")!
        Prefs.registerDefaults(d)
        #expect(d.string(forKey: Prefs.planner) == PlannerMode.local.rawValue)
    }
}
