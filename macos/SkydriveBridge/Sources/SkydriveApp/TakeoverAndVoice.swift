// User takeover: the tag check follows Freefall's InputTap (app/Sources/FreefallClient/InputTap.swift, MIT,
// Copyright (c) 2026 Freefall contributors; see THIRD_PARTY_NOTICES.md): events Skydrive posted carry
// `skydriveEventTag` and are ignored; anything else is the user. We use an NSEvent global monitor (no event tap).
import AppKit
import AVFoundation
import SkydriveExecutor

@MainActor
final class TakeoverMonitor {
    private var monitor: Any?
    private var lastFire: TimeInterval = 0

    /// Mouse clicks, scrolling and real pointer movement need no permission; key presses from other apps are
    /// only delivered once Accessibility is granted.
    func start(onUserInput: @escaping @MainActor () -> Void) {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown, .mouseMoved, .leftMouseDragged]) { [weak self] e in
            if e.cgEvent?.getIntegerValueField(.eventSourceUserData) == skydriveEventTag { return } // our own input
            if e.type == .mouseMoved || e.type == .leftMouseDragged, hypot(e.deltaX, e.deltaY) < 4 { return } // jitter
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard now - self.lastFire > 0.5 else { return }
                self.lastFire = now
                onUserInput()
            }
        }
    }

    func stop() { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
}

/// Spoken replies (text-to-speech, on device). Off by default.
@MainActor
final class SpeechOutput {
    private let synth = AVSpeechSynthesizer()
    func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        synth.stopSpeaking(at: .immediate)
        synth.speak(AVSpeechUtterance(string: String(t.prefix(600))))
    }
    func stop() { synth.stopSpeaking(at: .immediate) }
}
