// skydrive-probe: REAL-MAC validation of the parts unit tests can only simulate. Development tool, not shipped.
// Run from a terminal that already has Screen Recording and Accessibility permission:
//   swift run skydrive-probe            (all checks)
//   swift run skydrive-probe capture    (A + B only: no input events at all)
// A. ScreenCaptureKit through ScreenCapturer: frame rate, size, JPEG, sequencing, change gating, stop.
// B. Production AppModel + ScreenFrameSource + the real Node brain (scripted planner, not AI): frames cross the binary
//    WebSocket, capture stops on pause and on emergency stop, and frame geometry is dropped when capture stops.
// C. ComputerExecutor against a test window THIS PROCESS opens (a button, a text field, a password field):
//    clicks and typing only ever land on that window; nothing else on the Mac is touched.
// Never captures to disk; frames are counted and discarded. Uses an in-memory brain secret (no Keychain).
import AppKit
import ApplicationServices
import SkydriveCapture
import SkydriveExecutor
import SkydriveBrainClient
import SkydriveAppCore

let onlyCapture = CommandLine.arguments.contains("capture")
var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) { print(ok ? "  PASS" : "  FAIL", what); if !ok { failures += 1 } }
func nowS() -> Double { ProcessInfo.processInfo.systemUptime }

@MainActor func waitUntil(_ timeout: Double, _ cond: () -> Bool) async -> Bool {
    let end = nowS() + timeout
    while nowS() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
    return cond()
}

final class FrameLog: @unchecked Sendable {
    let lock = NSLock()
    var frames: [(seq: Int, t: Double, w: Int, h: Int, bytes: Int, jpeg: Bool, rect: [Int])] = []
    func add(_ f: CapturedFrame) {
        let jpeg = f.jpeg.count > 4 && f.jpeg[0] == 0xff && f.jpeg[1] == 0xd8
        lock.withLock { frames.append((f.seq, nowS(), f.width, f.height, f.jpeg.count, jpeg, f.changedRect)) }
    }
    var snapshot: [(seq: Int, t: Double, w: Int, h: Int, bytes: Int, jpeg: Bool, rect: [Int])] { lock.withLock { frames } }
}

// MARK: A. raw capture

@MainActor func probeCapture() async {
    print("A. ScreenCaptureKit (real)")
    check(ScreenCapturer.hasPermission, "Screen Recording permission present for this process")
    guard ScreenCapturer.hasPermission else { return }
    let log = FrameLog()
    final class Box: @unchecked Sendable { var cap: ScreenCapturer? }
    let box = Box()
    let cap = ScreenCapturer { f in log.add(f); box.cap?.frameDelivered() } // deliver at once: measures the sampler's cap
    box.cap = cap
    do { try await cap.start() } catch { check(false, "capture started: \(error)"); return }
    // Make the screen change for part of the run so the change gate has something to see.
    let w = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    w.level = .floating; w.title = "Skydrive probe: capture"; w.orderFrontRegardless()
    for i in 0..<20 { w.backgroundColor = i % 2 == 0 ? .systemRed : .systemBlue; try? await Task.sleep(nanoseconds: 150_000_000) }
    w.orderOut(nil)
    try? await Task.sleep(nanoseconds: 2_500_000_000) // static screen: only heartbeats expected
    cap.stop()
    let stoppedAt = nowS()
    try? await Task.sleep(nanoseconds: 1_500_000_000)
    let fr = log.snapshot
    let during = fr.filter { $0.t <= stoppedAt }
    let span = (during.last?.t ?? 0) - (during.first?.t ?? 0)
    let fps = span > 0 ? Double(during.count - 1) / span : 0
    print(String(format: "  frames=%d over %.1fs (%.2f fps), size=%dx%d, jpeg %d-%d KB",
                 during.count, span, fps, fr.first?.w ?? 0, fr.first?.h ?? 0,
                 (fr.map(\.bytes).min() ?? 0) / 1024, (fr.map(\.bytes).max() ?? 0) / 1024))
    check(during.count >= 5, "frames arrive continuously")
    check(fps <= 4.3, "rate capped at 4 fps")
    check(fr.allSatisfy { max($0.w, $0.h) <= 1280 }, "long edge <= 1280 px")
    check(fr.allSatisfy(\.jpeg), "payload is JPEG")
    check(zip(fr, fr.dropFirst()).allSatisfy { $0.seq < $1.seq }, "sequence numbers increase")
    let tail = during.filter { $0.t > stoppedAt - 2.0 }
    // Informational: whether the last 2 s were "static" depends on what else is animating on this Mac.
    print("  info: \(tail.count) frame(s) in the last 2 s after the test window closed (only heartbeats if nothing else moved)")
    check(fr.filter { $0.t > stoppedAt + 0.3 }.isEmpty, "no frames after stop")
}

// MARK: B. AppModel + real brain

@MainActor func probeAppModel() async {
    print("B. AppModel + ScreenFrameSource + real brain (scripted planner, not AI)")
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].map(URL.init(fileURLWithPath:)).first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
        check(false, "node found"); return
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-probe-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var settings = BrainLaunchSettings(repoRoot: repo, node: node)
    settings.port = Int.random(in: 30000...39999)
    settings.lockFile = dir.appendingPathComponent("brain.lock")
    let model = AppModel(secretStore: InMemorySecretStore(), makeLauncher: { [settings] in try settings.supervisor(planner: .scripted) },
                         frameSource: ScreenFrameSource(), executor: nil)
    defer { model.shutdown() }
    model.startBrain()
    check(await waitUntil(10) { model.phase == .ready }, "brain started and connected (phase \(model.phase))")
    model.startSession()
    check(await waitUntil(5) { model.phase == .active }, "session active")
    check(await waitUntil(5) { model.framesSent >= 2 }, "real frames sent over the binary WebSocket (\(model.framesSent))")
    let before = model.transcript.count
    _ = model.send("[frame]")
    _ = await waitUntil(5) { model.transcript.dropFirst(before).contains { $0.kind == .assistant && $0.done } }
    let summary = model.transcript.last { $0.kind == .assistant && $0.done }?.footnote ?? "none"
    print("  brain says: \(summary)")
    check(summary.hasPrefix("fixture saw frame ") && !summary.hasSuffix("no frame"), "brain received a real frame")
    model.pause()
    let atPause = model.framesSent
    try? await Task.sleep(nanoseconds: 1_500_000_000)
    check(model.framesSent == atPause, "pause stops capture (\(model.framesSent - atPause) frames after pause)")
    check(model.frames.count == 0, "frame geometry dropped on pause")
    _ = await waitUntil(3) { model.facts.brainSessionState == "paused" }
    model.resume()
    check(await waitUntil(5) { model.phase == .active && model.framesSent > atPause }, "continue resumes capture")
    model.emergencyStop(reason: "probe")
    let atStop = model.framesSent
    try? await Task.sleep(nanoseconds: 1_500_000_000)
    check(model.framesSent == atStop, "emergency stop ends capture")
    check(model.phase == .stopped("probe"), "phase Stopped")
}

// MARK: C. executor against our own window

@MainActor final class TestWindow: NSObject {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
    let button = NSButton(title: "Probe button", target: nil, action: nil)
    let field = NSTextField(frame: NSRect(x: 20, y: 100, width: 380, height: 28))
    let secure = NSSecureTextField(frame: NSRect(x: 20, y: 60, width: 380, height: 28))
    var presses = 0
    override init() {
        super.init()
        window.title = "Skydrive probe: test window (safe to ignore)"
        button.frame = NSRect(x: 20, y: 150, width: 200, height: 32)
        button.target = self; button.action = #selector(pressed)
        for v in [button, field, secure] as [NSView] { window.contentView?.addSubview(v) }
        window.level = .floating
        window.center()
    }
    @objc func pressed() { presses += 1 }
    /// Global Quartz point (top-left origin) of a view's centre.
    func centre(_ v: NSView) -> CGPoint {
        let r = window.convertToScreen(v.convert(v.bounds, to: nil))
        let mainH = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: r.midX, y: mainH - r.midY)
    }
}

@MainActor func probeExecutor() async {
    print("C. ComputerExecutor on the probe's own window (real events)")
    check(AXIsProcessTrusted(), "Accessibility permission present for this process")
    guard AXIsProcessTrusted() else { return }
    let tw = TestWindow()
    NSApp.activate(ignoringOtherApps: true)
    tw.window.makeKeyAndOrderFront(nil)
    try? await Task.sleep(nanoseconds: 600_000_000)
    // On the main thread, like AppModel.run: an AX action on an element of THIS process runs synchronously on the
    // calling thread, so calling from a background thread would run AppKit code off-main (found by this probe).
    let ex = ComputerExecutor()
    func run(_ a: ExecAction) async -> ExecResult { let r = ex.execute(a); try? await Task.sleep(nanoseconds: 50_000_000); return r }

    let r1 = await run(.click(tw.centre(tw.button)))
    _ = await waitUntil(2) { tw.presses > 0 }
    print("  click via \(r1.via)")
    check(r1.ok && tw.presses == 1, "click pressed the button exactly once")

    let r2 = await run(.click(tw.centre(tw.field)))
    _ = await waitUntil(1) { tw.window.firstResponder is NSTextView }
    // Keystrokes go to whichever app has focus: only type if it is provably this probe's own field.
    guard NSApp.isActive, tw.window.isKeyWindow, tw.window.firstResponder is NSTextView else {
        check(false, "probe window has keyboard focus (skipping typing so nothing reaches another app)")
        tw.window.orderOut(nil); return
    }
    let r3 = await run(.typeText("hello skydrive"))
    _ = await waitUntil(2) { tw.field.stringValue == "hello skydrive" }
    print("  focus via \(r2.via), typing via \(r3.via)")
    check(r3.ok && tw.field.stringValue == "hello skydrive", "typed text landed in the field (\"\(tw.field.stringValue)\")")

    _ = await run(.click(tw.centre(tw.secure)))
    try? await Task.sleep(nanoseconds: 400_000_000)
    guard NSApp.isActive, tw.window.isKeyWindow, (tw.window.firstResponder as? NSText)?.delegate === tw.secure else {
        check(false, "password field focused (skipping so nothing reaches another app)"); tw.window.orderOut(nil); return
    }
    let r4 = await run(.typeText("should-not-appear"))
    try? await Task.sleep(nanoseconds: 400_000_000)
    check(!r4.ok && r4.error == "refused: password field" && tw.secure.stringValue.isEmpty, "password field refused, nothing typed")

    guard NSApp.isActive, tw.window.isKeyWindow else { check(false, "focus kept for key chord"); tw.window.orderOut(nil); return }
    let r5 = await run(.keyPress(["cmd", "a"]))
    check(r5.ok, "key chord posted")
    tw.window.orderOut(nil)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
Task { @MainActor in
    await probeCapture()
    await probeAppModel()
    if !onlyCapture { await probeExecutor() }
    print(failures == 0 ? "ALL REAL-MAC CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
    exit(failures == 0 ? 0 : 1)
}
app.run()
