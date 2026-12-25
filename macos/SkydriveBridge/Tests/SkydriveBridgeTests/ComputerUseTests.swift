// Stage 5: components adapted from Freefall (capture sampling, frame geometry, change gate, executor) and the
// end-to-end computer-use flow in AppModel. No permissions are requested and nothing reaches the OS:
// a fake FrameSource stands in for ScreenCaptureKit, a RecordingPoster records the CGEvents the executor would
// post, and a fake AX layer stands in for Accessibility. The brain is the real src/brain/main.js with the
// scripted test planner (not AI).
import Testing
import Foundation
import CoreGraphics
@testable import SkydriveProtocol
@testable import SkydriveSafety
@testable import SkydriveBrainClient
@testable import SkydriveCapture
@testable import SkydriveExecutor
import SkydriveAccessibility
@testable import SkydriveAppCore

// MARK: - Pure components

@Suite struct CaptureSampling {
    @Test func capsTheFrameRate() {
        var s = FrameSampler(maxFPS: 4, heartbeat: 2)
        let r1 = s.shouldSend(now: 0, changed: true)
        #expect(r1); s.sent()
        let r2 = s.shouldSend(now: 0.1, changed: true)
        #expect(!r2, "faster than 4 fps is held back")
        let r3 = s.shouldSend(now: 0.25, changed: true)
        #expect(r3)
    }

    @Test func unchangedFramesOnlyGoOutAsHeartbeat() {
        var s = FrameSampler(maxFPS: 4, heartbeat: 2)
        let r4 = s.shouldSend(now: 0, changed: true)
        #expect(r4); s.sent()
        let r5 = s.shouldSend(now: 1, changed: false)
        #expect(!r5)
        let r6 = s.shouldSend(now: 2.1, changed: false)
        #expect(r6, "heartbeat")
    }

    @Test func backpressureDropsWhileAFrameIsInFlight() {
        var s = FrameSampler(maxFPS: 4, heartbeat: 2)
        let r7 = s.shouldSend(now: 0, changed: true)
        #expect(r7)
        let r8 = s.shouldSend(now: 1, changed: true)
        #expect(!r8, "previous frame not yet delivered")
        #expect(s.dropped == 1)
        s.sent()
        let r9 = s.shouldSend(now: 1.1, changed: true)
        #expect(r9)
    }

    @Test func frameSizeCapsTheLongEdgeAt1280() {
        let (w, h) = FrameMapping.frameSize(widthPt: 1512, heightPt: 982, scale: 2)
        #expect(w == 1280); #expect(h == 831)
        let (w2, h2) = FrameMapping.frameSize(widthPt: 800, heightPt: 600, scale: 1)
        #expect(w2 == 800 && h2 == 600, "small displays are not upscaled")
    }

    @Test func frameToGlobalUsesTheFramesDisplay() {
        // A second display to the right of the main one, 2x, frame scaled to 1280 wide.
        let d = DisplayGeometry(id: 2, x: 1512, y: 0, widthPt: 1920, heightPt: 1080, scale: 2)
        let m = FrameMapping(shotW: 1280, shotH: 720, display: d)
        let g = m.toGlobal(640, 360)
        #expect(abs(g.x - (1512 + 960.75)) < 0.01); #expect(abs(g.y - 540.75) < 0.01)
        let clamped = m.toGlobal(99_999, -5)
        #expect(clamped.x < 1512 + 1920 && clamped.y > 0, "out-of-frame coordinates are clamped onto the display")
        #expect(m.toShot(g.x, g.y)?.x == 640)
        #expect(m.toShot(100, 100) == nil, "point on another display")
    }

    @Test func gateReportsOnlyRealChanges() {
        var gate = FrameGate()
        var a = [UInt8](repeating: 100, count: FrameGate.cols * FrameGate.rows)
        let r10 = gate.feed(a, width: 1280, height: 800)
        #expect(r10 == [0, 0, 1280, 800], "first frame is a full change")
        let r11 = gate.feed(a, width: 1280, height: 800)
        #expect(r11 == nil)
        a[5] = 103
        let r12 = gate.feed(a, width: 1280, height: 800)
        #expect(r12 == nil, "noise under the threshold")
        a[FrameGate.cols * 10 + 20] = 200
        let r = gate.feed(a, width: 1280, height: 800)
        #expect(r == [100, 50, 5, 5])
    }

    @Test func mappingStoreIsBounded() {
        let s = FrameMappingStore(limit: 3)
        let m = FrameMapping(shotW: 10, shotH: 10, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 10, heightPt: 10, scale: 1))
        for i in 0..<5 { s.record("f\(i)", m) }
        #expect(s.count == 3)
        #expect(s.mapping(for: "f0") == nil, "evicted frame ids no longer resolve")
        #expect(s.mapping(for: "f4") != nil)
        #expect(s.mapping(for: nil) != nil, "no id: the latest frame")
        s.clear(); #expect(s.mapping(for: nil) == nil)
    }
}

final class FakeAX: AXActing, @unchecked Sendable {
    var secure = false, handlesClick = false, handlesInsert = false
    var clicks: [CGPoint] = [], inserted: [String] = []
    func axClick(at p: CGPoint) -> String? { clicks.append(p); return handlesClick ? "ax:AXPress" : nil }
    func axInsert(_ text: String) -> String? { inserted.append(text); return handlesInsert ? "ax:AXSelectedText" : nil }
    func focusedIsSecure() -> Bool { secure }
}

@Suite struct Executor {
    @Test func scrollConvertsPageDirectionToWheelDirection() {
        final class WheelRecorder: EventPoster {
            var deltas: [Int64] = []
            func post(_ event: CGEvent) {
                if event.type == .scrollWheel {
                    deltas.append(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
                }
            }
        }
        let recorder = WheelRecorder()
        let executor = ComputerExecutor(poster: recorder, ax: nil)
        for dy: Int32 in [360, -120] {
            #expect(executor.execute(.scroll(CGPoint(x: 100, y: 100), dx: 0, dy: dy)).ok)
        }
        #expect(recorder.deltas == [-360, 120])
    }

    @Test func clickFallsBackToTaggedEvents() {
        let rec = RecordingPoster(), ax = FakeAX()
        let r = ComputerExecutor(poster: rec, ax: ax).execute(.click(CGPoint(x: 10, y: 20)))
        #expect(r == ExecResult(ok: true, via: "events"))
        #expect(rec.events.map(\.type) == [.leftMouseDown, .leftMouseUp])
        #expect(rec.events.allSatisfy { $0.tag == skydriveEventTag }, "our events are tagged so takeover ignores them")
        #expect(rec.events[0].location == CGPoint(x: 10, y: 20))
    }

    @Test func accessibilityPathIsPreferred() {
        let rec = RecordingPoster(), ax = FakeAX(); ax.handlesClick = true
        let r = ComputerExecutor(poster: rec, ax: ax).execute(.click(CGPoint(x: 1, y: 2)))
        #expect(r.via == "ax:AXPress"); #expect(rec.events.isEmpty)
    }

    @Test func neverTypesIntoAPasswordField() {
        let rec = RecordingPoster(), ax = FakeAX(); ax.secure = true; ax.handlesInsert = true
        let r = ComputerExecutor(poster: rec, ax: ax).execute(.typeText("hunter2"))
        #expect(!r.ok); #expect(r.error == "refused: password field")
        #expect(rec.events.isEmpty); #expect(ax.inserted.isEmpty, "the text never reaches AX either")
    }

    @Test func typingUsesUnicodeChunks() {
        let rec = RecordingPoster()
        let r = ComputerExecutor(poster: rec, ax: FakeAX()).execute(.typeText(String(repeating: "é", count: 20)))
        #expect(r.ok)
        #expect(rec.events.count == 4, "20 UTF-16 units = 2 chunks x (down, up)")
    }

    @Test func keyChords() {
        let rec = RecordingPoster()
        let ex = ComputerExecutor(poster: rec, ax: nil)
        #expect(ex.execute(.keyPress(["cmd", "shift", "t"])).ok)
        #expect(rec.events.count == 2)
        #expect(rec.events[0].flags.contains(.maskCommand) && rec.events[0].flags.contains(.maskShift))
        #expect(ex.execute(.keyPress(["cmd", "="])).ok, "zoom in punctuation key")
        #expect(ex.execute(.keyPress(["cmd", "-"])).ok, "zoom out punctuation key")
        #expect(ex.execute(.keyPress(["cmd", "["])).ok, "go back punctuation key")
        #expect(ex.execute(.keyPress(["cmd", "]"])).ok, "go forward punctuation key")
        #expect(ex.execute(.keyPress(["f5"])).ok, "function key f5")
        #expect(!ex.execute(.keyPress(["cmd", "notakey"])).ok, "unknown keys fail instead of guessing")
        #expect(!ex.execute(.click(CGPoint(x: Double.nan, y: 0))).ok)
    }

    @Test func typingDoesNotSplitEmojiSurrogatePairsAcrossChunks() {
        // 15 ASCII units + 2-unit emoji ("😀") = 17 UTF-16 units; chunk boundary at 16 must step back to 15
        let rec = RecordingPoster()
        let text = String(repeating: "a", count: 15) + "😀"
        let r = ComputerExecutor(poster: rec, ax: nil).execute(.typeText(text))
        #expect(r.ok)
        #expect(rec.events.count == 4, "chunk 1 (15 ASCII) + chunk 2 (2-unit emoji), each with down+up")
    }

    @MainActor @Test func proposalTranslation() {
        func p(_ type: String, _ params: [String: JSONValue]) -> ActionProposal {
            ActionProposal(Envelope(type: "action.propose", session: "s1234567", data: [
                "action_id": .string("a1234567"), "type": .string(type), "params": .object(params),
                "risk": .object(["level": .string("low")]), "expires_at": .number(Double(Envelope.nowMs() + 10_000))]))!
        }
        let pt = CGPoint(x: 5, y: 6)
        #expect(AppModel.execAction(for: p("click", [:]), at: pt) == .click(pt))
        #expect(AppModel.execAction(for: p("click", [:]), at: nil) == nil, "no frame geometry, no click")
        #expect(AppModel.execAction(for: p("type_text", ["text": .string("hi")]), at: nil) == .typeText("hi"))
        #expect(AppModel.execAction(for: p("key_press", ["keys": .array([.string("cmd"), .string("c")])]), at: nil) == .keyPress(["cmd", "c"]))
        #expect(AppModel.execAction(for: p("run_shell", ["cmd": .string("rm -rf ~")]), at: pt) == nil, "no shell action exists")
    }
}

// MARK: - End to end: fake screen -> real brain -> Swift gate -> recorded input

/// Emits a tiny JPEG every 50 ms until stopped. Never touches ScreenCaptureKit.
final class FakeFrameSource: FrameSource, @unchecked Sendable {
    let lock = NSLock()
    var permission = true, requested = 0, starts = 0, running = false
    var hasPermission: Bool { lock.withLock { permission } }
    func requestPermission() { lock.withLock { requested += 1 } }
    func start(onFrame: @escaping @Sendable (CapturedFrame) -> Void, onError: @escaping @Sendable (String) -> Void) async throws {
        lock.withLock { starts += 1; running = true }
        let d = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1280, heightPt: 800, scale: 1)
        Task.detached { [weak self] in
            var seq = 0
            while self?.lock.withLock({ self?.running }) == true {
                seq += 1
                onFrame(CapturedFrame(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), seq: seq, capturedAtMs: Envelope.nowMs(),
                                      width: 1280, height: 800, display: d, changedRect: [0, 0, 1280, 800]))
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }
    func stop() { lock.withLock { running = false } }
    func frameDelivered() {}
    var isRunning: Bool { lock.withLock { running } }
}

@MainActor
final class ComputerHarness {
    let dir: URL
    var settings: BrainLaunchSettings
    let frames = FakeFrameSource()
    let poster = RecordingPoster()
    let ax = FakeAX()
    let opener = FakeAppOpener()
    let customOpener: AppOpening?
    let collector: (@Sendable () -> (appName: String, elements: [AXCollectedElement]))?
    let planner: PlannerMode
    let resolver: (@Sendable (ActionProposal) -> InspectedElement?)?
    var cues: [OverlayCue] = []
    lazy var model: AppModel = {
        let m = AppModel(secretStore: InMemorySecretStore(), makeLauncher: { [settings, planner] in try settings.supervisor(planner: planner) },
                         targetResolver: resolver, frameSource: frames, executor: ComputerExecutor(poster: poster, ax: ax, opener: customOpener ?? opener), elementsCollector: collector)
        m.onCue = { [weak self] in self?.cues.append($0) }
        return m
    }()

    init(planner: PlannerMode = .scripted, resolver: (@Sendable (ActionProposal) -> InspectedElement?)? = nil, customOpener: AppOpening? = nil,
         collector: (@Sendable () -> (appName: String, elements: [AXCollectedElement]))? = nil) throws {
        self.collector = collector
        guard let node = findNode() else { throw LaunchConfigError.nodeNotFound }
        self.planner = planner; self.resolver = resolver; self.customOpener = customOpener
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-cu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        settings = BrainLaunchSettings(repoRoot: repoRoot, node: node)
        settings.port = freePort()
        settings.lockFile = dir.appendingPathComponent("brain.lock")
    }
    func cleanup() { model.shutdown(); try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    func until(_ what: String, timeout: Double = 8, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
        Issue.record("timed out waiting for \(what); phase \(model.phase), transcript \(model.transcript.map { "\($0.text) | \($0.footnote ?? "")" })")
        return false
    }
    func active() async {
        model.startBrain(); await until("ready") { model.phase == .ready }
        model.startSession(); await until("active") { model.phase == .active }
    }
    var summary: String? { model.transcript.last { $0.kind == .assistant && $0.done }?.footnote }
    func instruction(_ text: String) async {
        let before = model.transcript.filter { $0.kind == .assistant && $0.done }.count
        #expect(model.send(text))
        await until("instruction done") { model.transcript.filter { $0.kind == .assistant && $0.done }.count > before }
    }
}

@Suite(.serialized) @MainActor struct ComputerUseFlow {

    @Test func framesFlowOnlyWhileTheSessionIsActive() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.startBrain(); await h.until("ready") { h.model.phase == .ready }
        #expect(!h.frames.isRunning, "no capture without a session")
        h.model.startSession(); await h.until("active") { h.model.phase == .active }
        await h.until("capturing") { h.frames.isRunning && h.model.framesSent > 0 }
        await h.instruction("[frame]")
        #expect(h.summary == "fixture saw frame 1280x800", "frames reach the brain over the binary transport")
        h.model.pause()
        #expect(!h.frames.isRunning, "pause stops capture immediately")
        await h.until("brain paused") { h.model.facts.brainSessionState == "paused" }
        h.model.resume(); await h.until("active again") { h.model.phase == .active }
        await h.until("capturing again") { h.frames.isRunning }
        h.model.emergencyStop(reason: "test")
        #expect(!h.frames.isRunning)
    }

    @Test func observationOffMeansNoCapture() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.observationEnabled = false
        await h.active()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.frames.starts == 0)
    }

    @Test func missingPermissionAsksOnceAndExplains() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.frames.permission = false
        await h.active()
        await h.until("hint") { h.model.captureStatus?.contains("Screen access needed") == true }
        #expect(h.frames.requested == 1); #expect(h.frames.starts == 0)
    }

    @Test func executionOffSkipsAndPostsNothing() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        await h.active()
        await h.instruction("[propose] click send")
        #expect(h.summary == "fixture finished; client reported skipped")
        #expect(h.poster.events.isEmpty)
        #expect(h.cues.contains { $0.kind == .proposed }, "the overlay shows where it would have clicked")
    }

    @Test func unverifiedClickWaitsForAllowThenRuns() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        await h.until("frames") { h.model.framesSent > 0 }
        #expect(h.model.send("[propose] click send"))
        await h.until("confirmation card") { h.model.pendingConfirmation != nil }
        #expect(h.poster.events.isEmpty, "nothing happens before Allow")
        #expect(h.cues.last?.kind == .confirming)
        h.model.confirmPending()
        await h.until("done") { h.summary != nil }
        #expect(h.summary == "fixture finished; client reported executed")
        #expect(h.poster.events.map(\.type) == [.leftMouseDown, .leftMouseUp])
        #expect(h.poster.events.first?.location == CGPoint(x: 100.5, y: 200.5), "frame pixel mapped through the frame's display")
    }

    @Test func dontAllowDenies() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        await h.until("frames") { h.model.framesSent > 0 }
        #expect(h.model.send("[propose] click send"))
        await h.until("confirmation card") { h.model.pendingConfirmation != nil }
        h.model.denyPending()
        await h.until("done") { h.summary != nil }
        #expect(h.summary == "fixture finished; client reported denied")
        #expect(h.poster.events.isEmpty)
    }

    @Test func confirmationTimeoutCancels() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.executionEnabled = true
        h.model.confirmationTimeout = 0.3
        await h.active()
        await h.until("frames") { h.model.framesSent > 0 }
        #expect(h.model.send("[propose] click send"))
        await h.until("done") { h.summary != nil }
        #expect(h.summary == "fixture finished; client reported denied")
        #expect(h.model.pendingConfirmation == nil); #expect(h.poster.events.isEmpty)
    }

    @Test func pauseWithdrawsAPendingConfirmation() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        await h.until("frames") { h.model.framesSent > 0 }
        #expect(h.model.send("[propose] click send"))
        await h.until("confirmation card") { h.model.pendingConfirmation != nil }
        h.model.pause()
        #expect(h.model.pendingConfirmation == nil)
        h.model.confirmPending() // a late click on Allow does nothing
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(h.poster.events.isEmpty)
    }

    @Test func userTakeoverPauses() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        await h.until("frames") { h.model.framesSent > 0 }
        #expect(h.model.send("[propose] click send"))
        await h.until("confirmation card") { h.model.pendingConfirmation != nil }
        h.model.userInputDetected()
        await h.until("paused") { h.model.phase == .paused }
        #expect(h.model.pendingConfirmation == nil); #expect(h.poster.events.isEmpty)
        #expect(!h.frames.isRunning)
        #expect(h.model.transcript.contains { $0.text.contains("You took over") })
    }

    @Test func takeoverIsIgnoredWhenNothingIsRunning() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        await h.active()
        h.model.userInputDetected()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(h.model.phase == .active, "using your Mac between instructions doesn't pause")
    }

    @Test func emergencyStopCancelsAPendingConfirmation() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        await h.until("frames") { h.model.framesSent > 0 }
        #expect(h.model.send("[propose] click send"))
        await h.until("confirmation card") { h.model.pendingConfirmation != nil }
        h.model.emergencyStop(reason: "Esc pressed twice")
        #expect(h.model.pendingConfirmation == nil)
        h.model.confirmPending()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(h.poster.events.isEmpty)
        #expect(h.model.phase == .stopped("Esc pressed twice"))
    }
}

// MARK: - Stage 6

final class FakeSpeech: SpeechEngine, @unchecked Sendable {
    var authProblem: String? = nil
    var authorizeCalls = 0, starts = 0, finishes = 0, cancels = 0
    var onDevice = true
    var partial: (@Sendable (String) -> Void)?, final: (@Sendable (String) -> Void)?, error: (@Sendable (String) -> Void)?
    func authorize(_ done: @escaping @Sendable (String?) -> Void) { authorizeCalls += 1; done(authProblem) }
    func start(onPartial: @escaping @Sendable (String) -> Void, onFinal: @escaping @Sendable (String) -> Void, onError: @escaping @Sendable (String) -> Void) throws {
        starts += 1; partial = onPartial; final = onFinal; error = onError
    }
    func finish() { finishes += 1 }
    func cancel() { cancels += 1 }
}

@MainActor func settle() async { for _ in 0..<5 { await Task.yield() }; try? await Task.sleep(nanoseconds: 20_000_000) }

@Suite(.serialized) @MainActor struct VoiceStates {
    func make(_ e: FakeSpeech = FakeSpeech()) -> (VoiceInput, FakeSpeech, Box) {
        let v = VoiceInput(engine: e); let sent = Box(); v.onTranscript = { sent.items.append($0) }; return (v, e, sent)
    }
    final class Box { var items: [String] = [] }

    @Test func handsFreeWaitsForSuccessAndNeverRestartsAfterCancellation() async {
        let (v, e, sent) = make()
        v.allowsFollowUp = { true }
        v.toggle(); await settle()
        e.final?("open notes"); await settle()
        #expect(v.awaitingFollowUp && v.state == .idle && e.starts == 1)
        v.replyEnded(success: true); await settle()
        #expect(v.state.isListening && e.starts == 2)
        e.final?("scroll down"); await settle()
        v.cancel()
        v.replyEnded(success: true); await settle()
        #expect(v.state == .idle && e.starts == 2)
        #expect(sent.items == ["open notes", "scroll down"])
    }

    @Test func followUpsRequireOptInAndStopOnFailureOrLostVisibility() async {
        let (v, e, _) = make()
        v.toggle(); await settle()
        e.final?("hello"); await settle()
        v.replyEnded(success: true); await settle()
        #expect(e.starts == 1)
        v.allowsFollowUp = { true }
        v.toggle(); await settle()
        e.final?("hello"); await settle()
        v.replyEnded(success: false); await settle()
        #expect(!v.awaitingFollowUp && e.starts == 2)
        v.toggle(); await settle()
        e.final?("hello"); await settle()
        v.allowsFollowUp = { false }
        v.replyEnded(success: true); await settle()
        #expect(e.starts == 3 && !v.state.isBusy)
    }

    @Test func pushToTalkSendsTheFinalTranscript() async {
        let (v, e, sent) = make()
        v.toggle(); await settle()
        #expect(v.state == .listening(partial: "")); #expect(v.onDevice)
        e.partial?("open the"); await settle()
        #expect(v.state == .listening(partial: "open the"))
        v.toggle(); #expect(v.state == .finishing(partial: "open the")); #expect(e.finishes == 1)
        e.final?("  open the calendar "); await settle()
        #expect(v.state == .idle); #expect(sent.items == ["open the calendar"])
    }

    @Test func sendsByItselfAfterAPause() async {
        let (v, e, sent) = make(); v.sendAfterSilence = 1.5
        v.toggle(); await settle()
        try? await Task.sleep(nanoseconds: 1_700_000_000)
        #expect(e.finishes == 0, "silence before any speech doesn't send")
        e.partial?("open"); await settle()
        try? await Task.sleep(nanoseconds: 120_000_000)
        e.partial?("open notes"); await settle()
        #expect(e.finishes == 0, "still talking")
        for _ in 0..<100 where e.finishes == 0 { try? await Task.sleep(nanoseconds: 50_000_000) }
        #expect(e.finishes == 1)
        e.final?("open notes"); await settle()
        #expect(sent.items == ["open notes"])
    }

    @Test func permissionDeniedExplainsAndNeverListens() async {
        let e = FakeSpeech(); e.authProblem = "Microphone access is off"
        let (v, _, sent) = make(e)
        v.toggle(); await settle()
        #expect(v.state == .failed("Microphone access is off")); #expect(e.starts == 0); #expect(sent.items.isEmpty)
    }

    @Test func noPermissionPromptUntilTheMicIsUsed() {
        let (_, e, _) = make()
        #expect(e.authorizeCalls == 0)
    }

    @Test func cancelDropsEverythingAndIgnoresLateResults() async {
        let (v, e, sent) = make()
        v.toggle(); await settle()
        e.partial?("delete all"); await settle()
        v.cancel()
        #expect(v.state == .idle); #expect(e.cancels >= 1)
        e.final?("delete all files"); await settle()
        #expect(sent.items.isEmpty, "a result arriving after cancel is never sent")
        #expect(v.state == .idle)
    }

    @Test func notConnectedMeansNoListening() async {
        let (v, e, _) = make(); v.canSend = { false }
        v.toggle(); await settle()
        if case .failed = v.state {} else { Issue.record("expected failed, got \(v.state)") }
        #expect(e.authorizeCalls == 0)
    }

    @Test func emptySpeechAndRecognizerErrors() async {
        let (v, e, sent) = make()
        v.toggle(); await settle(); v.toggle(); e.final?("   "); await settle()
        #expect(v.state == .failed("Didn't catch that. Try again.")); #expect(sent.items.isEmpty)
        v.toggle(); await settle(); e.error?("network down"); await settle()
        #expect(v.state == .failed("network down"))
        v.toggle(); await settle(); e.partial?("scroll down"); await settle(); v.toggle(); e.error?("late"); await settle()
        #expect(sent.items == ["scroll down"], "after the user pressed send, a late error doesn't lose what was heard")
    }

    @Test func listeningIsTimeLimited() async {
        let (v, e, _) = make(); v.maxListen = 0.1
        v.toggle(); await settle()
        try? await Task.sleep(nanoseconds: 250_000_000)
        #expect(e.finishes == 1)
        if case .finishing = v.state {} else { Issue.record("expected finishing, got \(v.state)") }
    }
}

@Suite struct MultiDisplay {
    // Main 1512x982 at (0,0); a 1920x1080 display to the LEFT (negative x) and one ABOVE (negative y), as macOS
    // arranges them in global (top-left origin) coordinates.
    @Test func leftAndAboveDisplaysMapToNegativeGlobals() {
        let left = FrameMapping(shotW: 1280, shotH: 720, display: DisplayGeometry(id: 2, x: -1920, y: 0, widthPt: 1920, heightPt: 1080, scale: 1))
        let g = left.toGlobal(0, 0)
        #expect(g.x < 0 && g.x > -1920); #expect(abs(g.x - (-1920 + 0.75)) < 0.01)
        #expect(left.toShot(g.x, g.y)?.x == 0)
        #expect(left.toShot(10, 10) == nil, "a point on the main display is not on this frame")
        let above = FrameMapping(shotW: 1280, shotH: 720, display: DisplayGeometry(id: 3, x: 0, y: -1080, widthPt: 1920, heightPt: 1080, scale: 2))
        let a = above.toGlobal(1279, 719)
        #expect(a.y < 0 && a.y > -1080); #expect(a.x < 1920)
    }

    @Test func sameFramePixelLandsOnDifferentDisplays() {
        let main = FrameMapping(shotW: 1280, shotH: 831, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2))
        let ext = FrameMapping(shotW: 1280, shotH: 720, display: DisplayGeometry(id: 2, x: 1512, y: -200, widthPt: 2560, heightPt: 1440, scale: 1))
        #expect(main.toGlobal(640, 400) != ext.toGlobal(640, 400), "geometry comes from the frame's own display")
        #expect(ext.toGlobal(640, 360).x > 1512)
    }
}

@Suite struct FrameStaleness {
    final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 1000) }
    @Test func oldFramesAreRefused() {
        let c = Clock()
        let s = FrameMappingStore(now: { c.t })
        let m = FrameMapping(shotW: 10, shotH: 10, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 10, heightPt: 10, scale: 1))
        s.record("frame0001", m)
        c.t += 5; #expect(s.mapping(for: "frame0001", maxAge: 20) != nil)
        c.t += 30; #expect(s.mapping(for: "frame0001", maxAge: 20) == nil, "frame too old to aim a click")
        #expect(s.mapping(for: nil, maxAge: 20) == nil)
    }
}

@Suite(.serialized) @MainActor struct PauseRace {
    @Test func continueRightAfterPauseStaysActive() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        await h.active()
        h.model.pause()
        h.model.resume() // before the brain has echoed the pause
        await h.until("brain active") { h.model.facts.brainSessionState == "active" && h.model.phase == .active }
        try await Task.sleep(nanoseconds: 400_000_000) // let any late echo arrive
        #expect(h.model.phase == .active, "a late echo of our own pause must not re-pause after Continue")
        #expect(h.model.safety.state == .active)
    }

    @Test func pauseStillWinsWhenNotContinued() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        await h.active()
        h.model.pause()
        await h.until("brain paused") { h.model.facts.brainSessionState == "paused" }
        #expect(h.model.phase == .paused); #expect(h.model.safety.state == .paused)
    }
}

final class FakeAppOpener: AppOpening, @unchecked Sendable {
    var opened: [String] = []
    var closed: [String] = []
    var openedURLs: [(URL, String?)] = []
    func openApp(named name: String) -> ExecResult {
        opened.append(name)
        return ExecResult(ok: true, via: "fake-open")
    }
    func closeApp(named name: String) -> ExecResult {
        closed.append(name)
        return ExecResult(ok: true, via: "fake-close")
    }
    func openURL(_ url: URL, inApp appName: String?) -> ExecResult {
        openedURLs.append((url, appName))
        return ExecResult(ok: true, via: "fake-open-url")
    }
}

@Suite struct SkydiveParity {
    @Test func executorRightClickDragAndOpenApp() {
        let rec = RecordingPoster()
        let opener = FakeAppOpener()
        let ex = ComputerExecutor(poster: rec, ax: FakeAX(), opener: opener)

        let rc = ex.execute(.rightClick(CGPoint(x: 40, y: 50)))
        #expect(rc == ExecResult(ok: true, via: "events"))
        #expect(rec.events.suffix(2).map(\.type) == [.rightMouseDown, .rightMouseUp])
        #expect(rec.events.allSatisfy { $0.tag == skydriveEventTag })

        let drag = ex.execute(.drag(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 110, y: 110)))
        #expect(drag == ExecResult(ok: true, via: "events"))
        #expect(rec.events.contains { $0.type == .leftMouseDragged })

        let open = ex.execute(.openApp("Safari"))
        #expect(open == ExecResult(ok: true, via: "fake-open"))
        #expect(opener.opened == ["Safari"])

        let close = ex.execute(.closeApp("Safari"))
        #expect(close == ExecResult(ok: true, via: "fake-close"))
        #expect(opener.closed == ["Safari"])

        let yt = URL(string: "https://www.youtube.com")!
        let openURL = ex.execute(.openURL(yt, app: "Google Chrome"))
        #expect(openURL == ExecResult(ok: true, via: "fake-open-url"))
        #expect(opener.openedURLs.first?.0 == yt && opener.openedURLs.first?.1 == "Google Chrome")
    }

    @Test func defaultsEnableRoutineAutonomy() {
        let suite = UserDefaults(suiteName: "skydrive-test-\(UUID().uuidString)")!
        Prefs.registerDefaults(suite)
        #expect(suite.bool(forKey: Prefs.executionEnabled) == true)
        #expect(suite.string(forKey: Prefs.safetyMode) == SafetyMode.routineAutonomous.rawValue)
    }

    @Test func gateRulesForOpenAppAndDrawings() {
        var gate = ActionGate()
        let now = Envelope.nowMs()
        func make(_ id: String, _ type: String, _ params: [String: JSONValue]) -> ActionProposal {
            ActionProposal(Envelope(type: "action.propose", session: "sess1234", data: [
                "action_id": .string(id), "type": .string(type), "params": .object(params),
                "risk": .object(["level": .string("low"), "requires_confirmation": .bool(false)]),
                "expires_at": .number(Double(now + 10_000)),
            ]))!
        }

        let safeOpen = gate.evaluate(make("act11111", "open_app", ["app": .string("Safari")]), currentSession: "sess1234", state: .active, nowMs: now)
        #expect(safeOpen == .allow)

        let riskyOpen = gate.evaluate(make("act22222", "open_app", ["app": .string("Terminal")]), currentSession: "sess1234", state: .active, nowMs: now)
        if case .needsConfirmation = riskyOpen {} else { Issue.record("Terminal should require confirmation") }

        let badOpen = gate.evaluate(make("act33333", "open_app", ["app": .string("../sh")]), currentSession: "sess1234", state: .active, nowMs: now)
        if case .needsConfirmation = badOpen {} else { Issue.record("path-like app name should not silently allow") }

        #expect(gate.evaluate(make("act44444", "draw_circle", ["x": .number(50), "y": .number(50)]), currentSession: "sess1234", state: .active, nowMs: now) == .allow)
        #expect(gate.evaluate(make("act77777", "open_url", ["url": .string("https://www.youtube.com"), "app": .string("Google Chrome")]), currentSession: "sess1234", state: .active, nowMs: now) == .allow)
        if case .reject = gate.evaluate(make("act88888", "open_url", ["url": .string("file:///etc/passwd")]), currentSession: "sess1234", state: .active, nowMs: now) {} else { Issue.record("file:// URL must be rejected") }
        #expect(gate.evaluate(make("act55555", "draw_arrow", ["from_x": .number(10), "from_y": .number(10), "x": .number(50), "y": .number(50)]), currentSession: "sess1234", state: .active, nowMs: now) == .allow)
        #expect(gate.evaluate(make("act66666", "clear_annotations", [:]), currentSession: "sess1234", state: .active, nowMs: now) == .allow)
    }

    @MainActor @Test func newProposalTranslations() {
        func p(_ type: String, _ params: [String: JSONValue]) -> ActionProposal {
            ActionProposal(Envelope(type: "action.propose", session: "s1234567", data: [
                "action_id": .string("a1234567"), "type": .string(type), "params": .object(params),
                "risk": .object(["level": .string("low")]), "expires_at": .number(Double(Envelope.nowMs() + 10_000)),
            ]))!
        }
        let from = CGPoint(x: 10, y: 20), to = CGPoint(x: 80, y: 90)
        #expect(AppModel.execAction(for: p("right_click", [:]), at: to) == .rightClick(to))
        #expect(AppModel.execAction(for: p("drag", [:]), at: to, from: from) == .drag(from: from, to: to))
        #expect(AppModel.execAction(for: p("open_app", ["app": .string("Notes")]), at: nil) == .openApp("Notes"))
        #expect(AppModel.execAction(for: p("close_app", ["app": .string("Notes")]), at: nil) == .closeApp("Notes"))
        #expect(AppModel.execAction(for: p("open_url", ["url": .string("https://www.youtube.com"), "app": .string("Google Chrome")]), at: nil) == .openURL(URL(string: "https://www.youtube.com")!, app: "Google Chrome"))
    }
}

@Test func chromeAddressKeys() {
    for c in "https://Example.org/a?x=1&y=2#test%" {
        #expect(ComputerExecutor.addressKey(c) != nil)
    }
    #expect(ComputerExecutor.addressKey(":")?.1.contains(.maskShift) == true)
    #expect(ComputerExecutor.addressKey("é") == nil)
}

@Test func pointerTakeoverDistinguishesJitterFromIntentionalMovement() {
    var drift = PointerDrift()
    for t in 0...20 {
        let jitterIgnored = !drift.moved(dx: 3, dy: 1, at: Double(t))
        #expect(jitterIgnored)
    }
    let firstIgnored = !drift.moved(dx: 4, dy: 0, at: 21)
    #expect(firstIgnored)
    let secondIgnored = !drift.moved(dx: 4, dy: 0, at: 21.05)
    #expect(secondIgnored)
    let burstDetected = drift.moved(dx: 4, dy: 0, at: 21.1)
    #expect(burstDetected)
    let swipeDetected = drift.moved(dx: 0, dy: 20, at: 23)
    #expect(swipeDetected)
}
