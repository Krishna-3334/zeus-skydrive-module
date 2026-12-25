// The control bar rendered OFF SCREEN in real model states (no window shown, no screen capture, no permission), and
// response-time measurements. Set SKYDRIVE_SNAPSHOT_DIR to also write the renders as PNG.
import Testing
import Foundation
import AppKit
import SwiftUI
@testable import SkydriveApp
@testable import SkydriveAppCore
@testable import SkydriveExecutor
@testable import SkydriveSafety

@MainActor private func render(_ name: String, _ m: AppModel, composer: Bool = true) async -> (height: CGFloat, blue: Int, red: Int, blossom: CGFloat) {
    let state = BarState(); state.composerOpen = composer
    let voice = VoiceInput(engine: FakeSpeech())
    var height: CGFloat = 0
    let view = ControlBarView(model: m, state: state, voice: voice, openSettings: {}, onStop: {}, onMinimize: {}, onHeight: { height = $0 })
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = NSRect(x: 0, y: 0, width: ControlBarController.width, height: 640)
    for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(nanoseconds: 30_000_000) }
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    var blue = 0, red = 0, top = Int.max, bottom = 0
    // Read the bitmap directly: colorAt() on every pixel would hold the main thread for seconds and skew latency tests.
    if let px = rep.bitmapData, rep.bitsPerSample == 8, rep.samplesPerPixel == 4 {
        for y in stride(from: 0, to: rep.pixelsHigh, by: 3) { for x in stride(from: 0, to: rep.pixelsWide, by: 3) {
            let o = y * rep.bytesPerRow + x * 4
            let r = Int(px[o]), g = Int(px[o + 1]), b = Int(px[o + 2]), alpha = Int(px[o + 3])
            guard alpha > 128 else { continue }
            if b > 190, r < 128 { blue += 1; if alpha > 200, y < rep.pixelsHigh / 9 { top = min(top, y); bottom = max(bottom, y) } }
            if r > 178, g < 90, b < 90 { red += 1 }
        } }
    }
    if let dir = ProcessInfo.processInfo.environment["SKYDRIVE_SNAPSHOT_DIR"] {
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }
    return (height, blue, red, CGFloat(max(0, bottom - top)) * host.bounds.height / CGFloat(rep.pixelsHigh))
}

@Suite(.serialized) @MainActor struct Interface {
    @Test func rendersEveryStateWithStopAndApproval() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.executionEnabled = true
        h.model.startBrain(); await h.until("ready") { h.model.phase == .ready }
        let ready = await render("1-ready", h.model)
        #expect(ready.blue > 100, "the blossom is drawn in blue"); #expect(ready.blossom > 44, "whole petals, not clipped: \(ready.blossom) pt"); #expect(ready.height < 230, "compact when idle: \(ready.height)")
        #expect(ready.red == 0, "no Stop button without a session")
        #expect(h.model.statusLine == "Ready")
        let collapsed = await render("2-blossom-and-pill", h.model, composer: false)
        #expect(collapsed.height < ready.height)

        h.model.startSession(); await h.until("active") { h.model.phase == .active }
        await h.until("frames") { h.model.framesSent > 0 }
        #expect(h.model.send("[hold] tidy my notes"))
        await h.until("text") { h.model.statusLine.contains("Scripted") }
        let working = await render("3-working", h.model)
        #expect(working.red > 50, "Stop is visible while working")
        #expect(h.model.send("[propose] send"), "a new request interrupts the running one")
        await h.until("card") { h.model.pendingConfirmation != nil }
        #expect(h.model.statusLine == "Needs your OK")
        let old = h.model.transcript.first { $0.text.contains("tidy") && $0.kind == .assistant }
        #expect(old?.done == true && old?.footnote?.contains("superseded") == true, "the interrupted reply is the one marked cancelled")
        #expect(h.model.transcript.last { $0.kind == .assistant }?.done == false, "the new request is still running")
        let approval = await render("4-approval", h.model, composer: false)
        #expect(approval.red > 50, "Stop stays visible during approval"); #expect(approval.height > collapsed.height + 60, "the approval card is shown")
        h.model.stop()
        #expect(h.model.statusLine == "Stopped by you")
        _ = await render("5-stopped", h.model)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!h.model.transcript.contains { $0.kind == .error }, "stopping during an approval is not an error")
    }

    @Test func takingOverStillPausesAfterAnInterruption() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        await h.active()
        #expect(h.model.send("[hold] first")); #expect(h.model.send("[hold] second"))
        await h.until("first cancelled") { h.model.transcript.contains { $0.footnote?.contains("superseded") == true } }
        h.model.userInputDetected()
        #expect(h.model.phase == .paused)
    }
}

/// An app that takes a second to launch.
private final class SlowOpener: AppOpening, @unchecked Sendable {
    let lock = NSLock(); var finished = false
    func openApp(named name: String) -> ExecResult { usleep(1_000_000); lock.withLock { finished = true }; return .init(ok: true, via: "slow") }
    func closeApp(named name: String) -> ExecResult { .init(ok: true, via: "slow") }
    func openURL(_ url: URL, inApp appName: String?) -> ExecResult { .init(ok: true, via: "slow") }
}

@Suite(.serialized) @MainActor struct Latency {
    private func ms(_ from: Double) -> Double { (ProcessInfo.processInfo.systemUptime - from) * 1000 }

    @Test func stopIsImmediateAndNotBlockedByASlowLaunch() async throws {
        let opener = SlowOpener()
        let h = try ComputerHarness(planner: .local, customOpener: opener); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        #expect(h.model.send("open Notes"))
        await h.until("launching") { h.model.transcript.contains { $0.kind == .proposal } }
        #expect(!opener.lock.withLock { opener.finished }, "the main actor runs while the app is still launching")
        let t = ProcessInfo.processInfo.systemUptime
        h.model.stop()
        let took = ms(t)
        #expect(h.model.safety.state == .halted)
        print(String(format: "LATENCY stop (local, during a slow launch): %.2f ms", took))
        #expect(took < 50)
        try await Task.sleep(nanoseconds: 1_100_000_000)
        if case .stopped = h.model.phase {} else { Issue.record("late launch result changed the phase: \(h.model.phase)") }
        #expect(!h.model.transcript.contains { $0.kind == .error })
    }

    @Test func simpleCommandRoundTrip() async throws {
        let h = try ComputerHarness(planner: .local, resolver: { _ in InspectedElement(role: "AXTextArea", bundleID: "com.apple.TextEdit") }); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active(); await h.until("frames") { h.model.framesSent > 0 }
        var all: [Double] = []
        for i in 1...30 {
            let t = ProcessInfo.processInfo.systemUptime
            #expect(h.model.send("press cmd+c"))
            while h.poster.events.count < i * 2, ms(t) < 3000 { try? await Task.sleep(nanoseconds: 500_000) }
            all.append(ms(t))
            await h.until("done") { h.model.transcript.last { $0.kind == .assistant }?.done == true }
        }
        all.sort()
        print(String(format: "LATENCY request -> key event: median %.1f ms, p95 %.1f ms, max %.1f ms (n=30)", all[15], all[28], all[29]))
        #expect(all[15] < 150)
    }
}
