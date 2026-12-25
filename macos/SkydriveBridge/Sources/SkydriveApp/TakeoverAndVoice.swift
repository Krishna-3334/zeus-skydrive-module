// User takeover: the tag check follows Freefall's InputTap (app/Sources/FreefallClient/InputTap.swift, MIT,
// Copyright (c) 2026 Freefall contributors; see THIRD_PARTY_NOTICES.md): events Skydrive posted carry
// `skydriveEventTag` and are ignored; anything else is the user. We use an NSEvent global monitor (no event tap).
import AppKit
import AVFoundation
import SkydriveExecutor
import SkydriveAppCore

@MainActor
final class TakeoverMonitor {
    private var monitor: Any?
    // Adapted from Opensky input-guard.js. Count displacement across small events.
    private var drift = PointerDrift()

    /// Mouse clicks, scrolling and real pointer movement need no permission; key presses from other apps are
    /// only delivered once Accessibility is granted.
    func start(onUserInput: @escaping @MainActor (String) -> Void) {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown, .mouseMoved, .leftMouseDragged]) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                if e.cgEvent?.getIntegerValueField(.eventSourceUserData) == skydriveEventTag {
                    self.drift = PointerDrift()
                    return
                }
                if e.type == .mouseMoved && !self.drift.moved(dx: e.deltaX, dy: e.deltaY, at: e.timestamp) { return }
                self.drift = PointerDrift()
                let reason: String
                switch e.type {
                case .scrollWheel:
                    // Momentum and end-of-gesture notifications can outlive the user's gesture.
                    guard e.momentumPhase.isEmpty, e.scrollingDeltaX != 0 || e.scrollingDeltaY != 0 else { return }
                    reason = "scroll"
                case .keyDown: reason = "key press"
                case .mouseMoved: reason = "pointer movement"
                case .leftMouseDragged: reason = "drag"
                default: reason = "mouse click"
                }
                onUserInput(reason)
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
