// skydrive-probe: REAL-MAC validation of the parts unit tests can only simulate. Development tool, not shipped.
// Run from a terminal that already has Screen Recording and Accessibility permission:
//   swift run skydrive-probe            (all checks)
//   swift run skydrive-probe capture    (A + B only: no input events at all)
//   swift run skydrive-probe live       (D only)
// A. ScreenCaptureKit through ScreenCapturer: frame rate, size, JPEG, sequencing, change gating, stop.
// B. Production AppModel + ScreenFrameSource + the real Node brain (scripted planner, not AI): frames cross the binary
//    WebSocket, capture stops on pause and on emergency stop, and frame geometry is dropped when capture stops.
// C. ComputerExecutor against a test window THIS PROCESS opens (a button, a text field, a password field):
//    clicks and typing only ever land on that window; nothing else on the Mac is touched.
// D. The whole path with the local planner: a request sent while the bar has the keyboard, real capture, real control names,
//    the real brain and gate, acting on a separate fixture app. Events are addressed to that process only.
// Never captures to disk; frames are counted and discarded. Uses an in-memory brain secret (no Keychain).
import AppKit
import ApplicationServices
import SkydriveAccessibility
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

// MARK: D. whole path on a separate fixture app

/// Runs as the child process. Reports what reached it, one line per event.
@MainActor final class Fixture: NSObject, NSTextViewDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
    let text = NSTextView(frame: NSRect(x: 20, y: 20, width: 380, height: 130))
    func log(_ s: String) { print(s); fflush(stdout) }
    func start() {
        window.title = "Skydrive probe: fixture (safe to ignore)"
        let b = NSButton(title: "Fixture Button", target: self, action: #selector(press)); b.frame = NSRect(x: 20, y: 180, width: 200, height: 32)
        window.contentView?.addSubview(b)
        let menu = NSMenu(), item = NSMenuItem(), sub = NSMenu(title: "File")
        let new = NSMenuItem(title: "New", action: #selector(newDoc), keyEquivalent: "n"); new.target = self
        sub.addItem(new); item.submenu = sub; menu.addItem(NSMenuItem()); menu.addItem(item); NSApp.mainMenu = menu
        text.delegate = self; text.isAutomaticTextReplacementEnabled = false
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    @objc func press() { log("press") }
    @objc func newDoc() { text.string = ""; window.contentView?.addSubview(text); window.makeFirstResponder(text); log("new") }
    func textDidChange(_ n: Notification) { log("text " + text.string) }
}

final class FixtureProcess: AppOpening, @unchecked Sendable {
    let lock = NSLock(); var proc: Process?; var lines: [(String, Double)] = []
    var pid: pid_t { lock.withLock { proc?.processIdentifier ?? 0 } }
    var isFront: Bool { pid != 0 && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
    func openApp(named: String) -> ExecResult {
        let p = Process(), pipe = Pipe()
        p.executableURL = Bundle.main.executableURL; p.arguments = ["fixture"]; p.standardOutput = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            self?.lock.withLock { for l in s.split(separator: "\n") { self?.lines.append((String(l), nowS())) } }
        }
        do { try p.run() } catch { return .init(ok: false, via: "none", error: "\(error)") }
        lock.withLock { proc = p }
        return .init(ok: true, via: "fixture")
    }
    func closeApp(named: String) -> ExecResult { .init(ok: false, via: "none", error: "not in the probe") }
    func openURL(_ url: URL, inApp: String?) -> ExecResult { .init(ok: false, via: "none", error: "not in the probe") }
    func time(of l: String) -> Double? { lock.withLock { lines.last { $0.0 == l }?.1 } }
    func count(_ l: String) -> Int { lock.withLock { lines.filter { $0.0 == l }.count } }
}
final class FixturePoster: EventPoster { let f: FixtureProcess; init(_ f: FixtureProcess) { self.f = f }; func post(_ e: CGEvent) { if f.pid != 0 { e.postToPid(f.pid) } } }
/// Real Accessibility actions, but only while the fixture is the app in front.
final class FixtureAX: AXActing {
    let f: FixtureProcess, ax = SystemAX(); init(_ f: FixtureProcess) { self.f = f }
    func axClick(at p: CGPoint) -> String? { f.isFront ? ax.axClick(at: p) : nil }
    func axInsert(_ t: String) -> String? { f.isFront ? ax.axInsert(t) : nil }
    func focusedIsSecure() -> Bool { ax.focusedIsSecure() }
}

@MainActor func probeLive() async {
    print("D. Whole path: bar has the keyboard -> local planner -> fixture app")
    guard AXIsProcessTrusted(), ScreenCapturer.hasPermission else { check(false, "permissions present for this process"); return }
    let repo = URL(fileURLWithPath: #filePath).pathComponents.dropLast(5).joined(separator: "/").replacingOccurrences(of: "//", with: "/")
    guard let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: FileManager.default.isExecutableFile(atPath:)) else { check(false, "node found"); return }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-probe-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var settings = BrainLaunchSettings(repoRoot: URL(fileURLWithPath: repo), node: URL(fileURLWithPath: node))
    settings.port = Int.random(in: 30000...39999); settings.lockFile = dir.appendingPathComponent("brain.lock")
    let fx = FixtureProcess(), frames = FrameMappingStore()
    defer { fx.lock.withLock { fx.proc }?.terminate() }
    let model = AppModel(secretStore: InMemorySecretStore(), makeLauncher: { [settings] in try settings.supervisor(planner: .local) },
                         targetResolver: AppModel.liveTargetResolver(frames: frames), frames: frames, frameSource: ScreenFrameSource(),
                         executor: ComputerExecutor(poster: FixturePoster(fx), ax: FixtureAX(fx), opener: fx),
                         elementsCollector: { AXElementCollector.collectFrontmost() })
    defer { model.shutdown() }
    model.executionEnabled = true
    let panel = ControlBarPanel(width: 360, height: 50), field = NSTextField(frame: NSRect(x: 10, y: 10, width: 340, height: 28))
    panel.contentView?.addSubview(field); panel.setFrameTopLeftPoint(NSPoint(x: 560, y: (NSScreen.main?.visibleFrame.maxY ?? 900) - 4))
    defer { panel.orderOut(nil) }
    func ask(_ t: String, release: Bool = true) async -> (String, Double) {
        panel.orderFrontRegardless(); panel.makeKey(); panel.makeFirstResponder(field) // as if the user had just typed it
        try? await Task.sleep(nanoseconds: 200_000_000)
        check(panel.isKeyWindow, "bar has the keyboard before \"\(t)\"")
        model.onYieldKeyboard = release ? { panel.releaseKeyboard() } : nil
        let n = model.transcript.count, t0 = nowS()
        _ = model.send(t)
        _ = await waitUntil(20) { model.transcript.dropFirst(n).contains { $0.kind == .assistant && $0.done } }
        try? await Task.sleep(nanoseconds: 150_000_000)
        return (model.transcript.last { $0.kind == .assistant }?.text ?? "", t0)
    }
    func ms(_ line: String, _ t0: Double) -> String { fx.time(of: line).map { String(format: "%.0f ms", ($0 - t0) * 1000) } ?? "never" }
    model.startBrain(); _ = await waitUntil(10) { model.phase == .ready }
    model.startSession(); check(await waitUntil(8) { model.phase == .active }, "session active")

    let hello = "Hello from the assistant clone."
    let (r1, t1) = await ask("open skydrive-probe then press cmd+n then type \"\(hello)\"")
    check(fx.count("new") == 1, "cmd+n reached the opened app"); check(fx.time(of: "text " + hello) != nil, "the text arrived exactly")
    print("  whole three-step request: \(ms("text " + hello, t1))"); if failures > 0 { print("  reply: \(r1)") }
    let (r2, _) = await ask("press cmd+n", release: false)
    check(fx.count("new") == 1 && r2.contains("own windows"), "control: without the fix the key press is refused")
    let priorNew = fx.count("new")
    let (r3, t3) = await ask("press cmd+n")
    check(fx.count("new") == priorNew + 1, "a single key press works right after typing in the bar"); print("  send to app event: \(ms("new", t3))"); if fx.count("new") != priorNew + 1 { print("  reply: \(r3)") }
    let (r4, t4) = await ask("click Fixture Button")
    check(fx.count("press") == 1, "click by name pressed the button once"); print("  send to app event: \(ms("press", t4))"); if fx.count("press") != 1 { print("  reply: \(r4)") }
    _ = await ask(#"click link "Fixture Button""#)
    check(fx.count("press") == 1, "wrong role did not click the button")
    _ = await ask(#"click button "Fixture Button""#)
    check(fx.count("press") == 2, "explicit button role pressed exactly once")
    let (r5, _) = await ask("what's on my screen")
    check(r5.contains("Fixture Button"), "describes the app in front")
}

let app = NSApplication.shared
if CommandLine.arguments.contains("fixture") {
    app.setActivationPolicy(.regular)
    let f = Fixture()
    DispatchQueue.main.async { f.start() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 90) { exit(0) } // never outlives a crashed probe for long
    app.run()
}
app.setActivationPolicy(.accessory)
Task { @MainActor in
    if CommandLine.arguments.contains("live") { await probeLive(); print(failures == 0 ? "ALL LIVE CHECKS PASSED" : "\(failures) CHECK(S) FAILED"); exit(failures == 0 ? 0 : 1) }
    await probeCapture()
    await probeAppModel()
    if !onlyCapture { await probeExecutor() }
    print(failures == 0 ? "ALL REAL-MAC CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
    exit(failures == 0 ? 0 : 1)
}
app.run()
