import SwiftUI
import AppKit
import ApplicationServices
import SkydriveAppCore

@main
struct SkydriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: delegate.model, bar: delegate.barState, actions: delegate)
        } label: {
            Image(systemName: MenuContent.symbol(for: delegate.model.phase))
        }
        .menuBarExtraStyle(.menu)
    }
}

/// Owns the long-lived objects: the model (brain + safety), the floating control bar, hotkeys and settings.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel.live()
    let barState = BarState()
    let hotKeys = HotKeyCenter()
    private var bar: ControlBarController?
    private var settings: SettingsWindowController?
    private var keyMonitor: Any?
    private let overlay = OverlayController()
    private let takeover = TakeoverMonitor()
    private let speech = SpeechOutput()
    private let voice = VoiceInput(engine: AppleSpeechEngine())

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory) // menu-bar app: no Dock icon
        NSApp.applicationIconImage = AppIcon.image(size: 512)

        // Push-to-talk: the final transcript is sent like typed text. Nothing is recorded or kept.
        voice.canSend = { [weak self] in self?.model.canType ?? false }
        voice.onTranscript = { [weak self] text in _ = self?.model.send(text) }
        let bar = ControlBarController(model: model, state: barState, voice: voice, openSettings: { [weak self] in self?.showSettings() })
        self.bar = bar

        // Ctrl+Space shows or hides the control bar. Esc is only grabbed while a session exists (see facts below).
        hotKeys.onToggleBar = { [weak self] in self?.toggleBar() }
        hotKeys.onEscape = { [weak self] in self?.model.escapePressed(); self?.speech.stop(); self?.voice.cancel() }
        hotKeys.registerToggle()
        model.onFactsChange = { [weak self] facts in
            let armed = facts.local != .halted && (facts.hasSession || facts.local == .active || facts.local == .paused)
            self?.hotKeys.setEscapeArmed(armed)
            // Interruptions: pausing, stopping or losing the brain cancels listening (nothing is sent).
            switch facts.phase {
            case .ready, .active: break
            default: if self?.voice.state.isBusy == true { self?.voice.cancel() }
            }
        }
        // When the control bar or settings has keyboard focus, Esc reaches us directly.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { self?.model.escapePressed(); self?.voice.cancel() }
            return e
        }

        // Overlay feedback for proposals and actions; spoken replies (opt-in); user takeover pauses a running instruction.
        model.onCue = { [weak self] cue in self?.overlay.show(cue) }
        model.onReplyFinished = { [weak self] text in
            if UserDefaults.standard.bool(forKey: Prefs.speakReplies) { self?.speech.speak(text) }
        }
        takeover.start { [weak self] in self?.model.userInputDetected() }

        if UserDefaults.standard.bool(forKey: Prefs.showBarAtLaunch) { bar.show() }
        if UserDefaults.standard.bool(forKey: Prefs.startBrainAtLaunch) { model.startBrain() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeys.unregisterAll()
        takeover.stop()
        overlay.clear()
        model.shutdown() // closes the socket and stops a brain we started (adopted brains are left alone)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // MARK: - Actions used by the menu and settings

    func toggleBar() { bar?.toggle() }
    func showBar() { bar?.show() }
    func repositionBar() { bar?.reposition() }

    func showSettings() {
        if settings == nil { settings = SettingsWindowController(model: model, bar: barState, actions: self) }
        settings?.show()
    }
}

/// Menu-bar menu. Every item maps to a real command; unavailable ones are disabled.
struct MenuContent: View {
    let model: AppModel
    let bar: BarState
    let actions: AppDelegate

    var body: some View {
        Text("Skydrive: \(model.phase.title)")
        if let d = model.phase.detail { Text(d) }
        if model.isScriptedPlanner { Text("Scripted test planner (not AI)") }
        if model.isRealAI { Text("Real AI: \(model.brainInfo?.planner ?? "")") }
        if let c = model.captureStatus { Text(c) }
        Divider()
        Button(bar.visible ? "Hide Control Bar" : "Show Control Bar") { actions.toggleBar() }
            .keyboardShortcut(.space, modifiers: .control)
        Divider()
        Button("Start Session") { model.startSession() }.disabled(!model.canStartSession)
        if model.phase == .paused {
            Button("Continue") { model.resume() }.disabled(!model.canResume)
        } else {
            Button("Pause") { model.pause() }.disabled(!model.canPause)
        }
        Button("Stop Session") { model.stop() }.disabled(!model.canStop)
        Button("Emergency Stop") { model.emergencyStop(reason: "Emergency stop from the menu bar") }
        Divider()
        Button("Restart Brain") { model.startBrain() }
        Button("Settings…") { actions.showSettings() }.keyboardShortcut(",")
        Divider()
        Button("Quit Skydrive") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    static func symbol(for phase: AppPhase) -> String {
        switch phase {
        case .active: "record.circle.fill"
        case .paused: "pause.circle"
        case .ready: "record.circle"
        case .stopped: "stop.circle"
        case .starting, .connecting, .reconnecting: "circle.dotted"
        case .disconnected: "circle.slash"
        case .error: "exclamationmark.circle"
        }
    }
}

/// Placeholder app icon drawn in code (no final artwork yet).
enum AppIcon {
    static func image(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            let inset = r.insetBy(dx: r.width * 0.1, dy: r.width * 0.1)
            let path = NSBezierPath(roundedRect: inset, xRadius: inset.width * 0.225, yRadius: inset.width * 0.225)
            NSGradient(colors: [NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.20, alpha: 1),
                                NSColor(calibratedRed: 0.20, green: 0.30, blue: 0.60, alpha: 1)])?.draw(in: path, angle: 90)
            let cfg = NSImage.SymbolConfiguration(pointSize: inset.width * 0.45, weight: .medium).applying(.init(paletteColors: [.white]))
            if let sym = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let s = sym.size
                sym.draw(in: NSRect(x: inset.midX - s.width / 2, y: inset.midY - s.height / 2, width: s.width, height: s.height))
            }
            return true
        }
    }
}
