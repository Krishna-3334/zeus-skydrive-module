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
        .commands {
            CommandMenu("Session") {
                SessionControls(actions: delegate)
            }
        }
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
    private lazy var permissions = PermissionSetupController(openSettings: { [weak self] in self?.showSettings() })
    private let takeover = TakeoverMonitor()
    private let speech = SpeechOutput()
    fileprivate let voice = VoiceInput(engine: AppleSpeechEngine())

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory) // menu-bar app: no Dock icon
        NSApp.applicationIconImage = AppIcon.image(size: 512)

        // Push-to-talk: the final transcript is sent like typed text. Nothing is recorded or kept.
        voice.canSend = { [weak self] in
            guard let self else { return false }
            return self.model.canType && self.model.pendingConfirmation == nil
        }
        voice.beforeListening = { [weak self] in
            self?.speech.stop()
            let delay = UserDefaults.standard.double(forKey: Prefs.speechPause)
            self?.voice.sendAfterSilence = (0.6...3).contains(delay) ? delay : 1.6
        }
        voice.allowsFollowUp = { [weak self] in
            guard let self else { return false }
            return UserDefaults.standard.bool(forKey: Prefs.handsFree)
                && !UserDefaults.standard.bool(forKey: Prefs.speakReplies)
                && self.barState.visible && self.barState.composerOpen
                && self.model.pendingConfirmation == nil
        }
        model.onRequestEnded = { [weak self] success in
            guard let self else { return }
            self.voice.replyEnded(success: success && self.model.phase == .active)
        }
        voice.onTranscript = { [weak self] text in
            guard let self else { return }
            if UserDefaults.standard.bool(forKey: "voiceTestOnly") { self.voice.cancel(); return }
            if ["stop listening", "stop listening.", "mute microphone", "mute microphone."].contains(text.lowercased()) {
                self.voice.cancel()
                return
            }
            if !self.model.send(text) { self.voice.cancel() }
        }
        let bar = ControlBarController(model: model, state: barState, voice: voice, stopSession: { [weak self] in self?.stopSession() }, openSettings: { [weak self] in self?.showSettings() })
        self.bar = bar

        // Shift+Space shows or hides the control bar. Esc is only grabbed while a session exists (see facts below).
        hotKeys.onToggleBar = { [weak self] in self?.toggleBar() }
        hotKeys.onEscape = { [weak self] in self?.model.escapePressed(); self?.speech.stop(); self?.voice.cancel() }
        hotKeys.onSpeak = { [weak self] in
            guard let self else { return }
            if !self.barState.visible { self.bar?.show() }
            self.barState.composerOpen = true
            guard self.model.canType, self.model.pendingConfirmation == nil else { return }
            self.speech.stop()
            self.voice.toggle()
        }
        hotKeys.registerSpeak()
        hotKeys.registerToggle()
        applyDockPolicy()
        overlay.onAnnotationCountChanged = { [weak self] count in self?.model.activeAnnotationCount = count }
        model.onFactsChange = { [weak self] facts in
            let armed = facts.local != .halted && (facts.hasSession || facts.local == .active || facts.local == .paused)
            self?.hotKeys.setEscapeArmed(armed)
            // Interruptions: pausing, stopping or losing the brain cancels listening (nothing is sent).
            if self?.model.pendingConfirmation != nil { self?.voice.cancel() }
            switch facts.phase {
            case .ready, .active: break
            default: self?.voice.cancel()
            }
        }
        // When the control bar or settings has keyboard focus, Esc reaches us directly.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { self?.model.escapePressed(); self?.speech.stop(); self?.voice.cancel() }
            return e
        }

        // Overlay feedback for proposals and actions; spoken replies (opt-in); user takeover pauses a running instruction.
        model.onCue = { [weak self] cue in self?.overlay.show(cue) }
        model.onReplyFinished = { [weak self] text in
            if UserDefaults.standard.bool(forKey: Prefs.speakReplies) { self?.speech.speak(text) }
        }
        takeover.start { [weak self] reason in self?.model.userInputDetected(reason: reason) }

        if UserDefaults.standard.bool(forKey: Prefs.showBarAtLaunch) { bar.show() }
        if UserDefaults.standard.bool(forKey: Prefs.startBrainAtLaunch) { model.startBrain() }
        permissions.showIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        voice.cancel()
        hotKeys.unregisterAll()
        takeover.stop()
        overlay.clear()
        model.shutdown() // closes the socket and stops a brain we started (adopted brains are left alone)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // MARK: - Actions used by the menu and settings

    var composerTitle: String {
        guard barState.visible else { return "Show Composer" }
        return model.canStop || voice.state.isBusy ? "Stop Skydrive and Hide Composer" : "Hide Composer"
    }

    func stopSession() {
        voice.cancel()
        speech.stop()
        if model.canStop { model.stop() }
    }

    func toggleVoice() {
        if voice.state.isBusy { voice.cancel(); return }
        guard model.canType else { return }
        if !barState.visible { bar?.show() }
        voice.toggle()
    }

    func toggleBar() { bar?.toggle() }
    func showBar() { bar?.show() }
    func showPermissions() { permissions.show() }
    func repositionBar() { bar?.reposition() }
    func refreshOverlayAccent() { overlay.refreshAccent() }

    func applyDockPolicy() {
        let showDock = UserDefaults.standard.bool(forKey: Prefs.showDockIcon)
        NSApp.setActivationPolicy(showDock ? .regular : .accessory)
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let toggleItem = NSMenuItem(title: composerTitle, action: #selector(dockToggleBar), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(dockOpenSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        return menu
    }

    @objc private func dockToggleBar() { toggleBar() }
    @objc private func dockOpenSettings() { showSettings() }

    func showSettings() {
        if settings == nil { settings = SettingsWindowController(model: model, bar: barState, actions: self) }
        settings?.show()
    }
}

private struct SessionControls: View {
    let actions: AppDelegate

    var body: some View {
        Button(actions.composerTitle) { actions.toggleBar() }
            .keyboardShortcut(.space, modifiers: .shift)
        Button(actions.voice.state.isBusy ? "Stop Voice" : "Start Voice") { actions.toggleVoice() }
            .disabled(!actions.model.canType && !actions.voice.state.isBusy)
        Button("Stop Skydrive") { actions.stopSession() }
            .disabled(!actions.model.canStop && !actions.voice.state.isBusy)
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
        if model.isLocalPlanner { Text("Simple commands on this Mac (no AI)") }
        if model.isScriptedPlanner { Text("Scripted test planner (not AI)") }
        if model.isRealAI { Text("Real AI: \(model.brainInfo?.planner ?? "")") }
        if let c = model.captureStatus { Text(c) }
        Divider()
        SessionControls(actions: actions)
        Divider()
        Button("Start Session") { model.startSession() }.disabled(!model.canStartSession)
        if model.phase == .paused {
            Button("Continue") { model.resume() }.disabled(!model.canResume)
        } else {
            Button("Pause") { model.pause() }.disabled(!model.canPause)
        }
        Button("Emergency Stop") { model.emergencyStop(reason: "Emergency stop from the menu bar") }
        Divider()
        // A restart ends an open session, so the menu only offers it when nothing is open (Settings asks first instead).
        Button("Restart Brain") { model.startBrain() }.disabled(model.restartInterruptsSession)
        Button("Permissions…") { actions.showPermissions() }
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
