import SwiftUI
import AppKit
import ApplicationServices
import ServiceManagement
import SkydriveAppCore
import SkydriveProtocol
import SkydriveSafety
import SkydriveBrainClient

/// Native settings window (an NSWindow we own, so it opens reliably from a menu-bar-only app).
@MainActor
final class SettingsWindowController {
    private let window: NSWindow

    init(model: AppModel, bar: BarState, actions: AppDelegate) {
        let host = NSHostingController(rootView: SettingsView(model: model, bar: bar, actions: actions))
        window = NSWindow(contentViewController: host)
        window.title = "Skydrive Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 580, height: 470))
        window.isReleasedWhenClosed = false
        window.center()
    }

    func show() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    let model: AppModel
    let bar: BarState
    let actions: AppDelegate

    var body: some View {
        TabView {
            GeneralSettings(bar: bar, actions: actions).tabItem { Label("General", systemImage: "gearshape") }
            AISettings(model: model).tabItem { Label("AI", systemImage: "sparkles") }
            SafetySettings(model: model).tabItem { Label("Safety", systemImage: "hand.raised") }
            PrivacySettings(model: model).tabItem { Label("Privacy", systemImage: "lock.shield") }
            AboutSettings(model: model).tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 580, height: 470)
    }
}

private struct GeneralSettings: View {
    let bar: BarState
    let actions: AppDelegate
    @AppStorage(Prefs.startBrainAtLaunch) private var startBrain = true
    @AppStorage(Prefs.showBarAtLaunch) private var showBar = true
    @AppStorage(Prefs.barPosition) private var position = "center"
    @AppStorage(Prefs.showDockIcon) private var showDockIcon = false
    @AppStorage(Prefs.overlayColor) private var overlayColor = OverlayAccentColor.blue.rawValue
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("Launch") {
                Toggle("Open Skydrive when you log in", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: { on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; loginError = nil }
                        catch { loginError = error.localizedDescription }
                        loginStatus = SMAppService.mainApp.status
                    }))
                if loginStatus == .requiresApproval {
                    Text("Approve Skydrive in System Settings › General › Login Items.").font(.caption).foregroundStyle(.secondary)
                }
                if let e = loginError { Text(e).font(.caption).foregroundStyle(.red) }
                Toggle("Start the local brain when Skydrive opens", isOn: $startBrain)
                Toggle("Show Dock icon", isOn: $showDockIcon)
                    .onChange(of: showDockIcon) { _, _ in actions.applyDockPolicy() }
            }
            Section("Control bar & overlay") {
                Toggle("Show the control bar when Skydrive opens", isOn: $showBar)
                Toggle("Control bar visible now", isOn: Binding(get: { bar.visible }, set: { if $0 != bar.visible { actions.toggleBar() } }))
                Picker("Position", selection: $position) {
                    ForEach(BarAnchor.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .onChange(of: position) { actions.repositionBar() }
                Picker("Overlay accent color", selection: $overlayColor) {
                    ForEach(OverlayAccentColor.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .onChange(of: overlayColor) { _, _ in actions.refreshOverlayAccent() }
                LabeledContent("Show or hide") {
                    Text(actions.hotKeys.toggleRegistered ? "⇧Space" : "⇧Space unavailable (taken by macOS or another app)")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Tap to speak") {
                    Text(actions.hotKeys.speakRegistered ? "⌃⇧Space" : "⌃⇧Space unavailable (taken by macOS or another app)")
                        .foregroundStyle(.secondary)
                }
                Text("You can also drag the bar to the left, centre or right of the top of any display.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AISettings: View {
    let model: AppModel
    @AppStorage(Prefs.planner) private var planner = PlannerMode.local.rawValue
    @AppStorage(Prefs.speakReplies) private var speakReplies = false
    @AppStorage(Prefs.handsFree) private var handsFree = false
    @AppStorage(Prefs.speechPause) private var speechPause = 1.6
    @AppStorage("voiceAllowServer") private var voiceAllowServer = false
    @AppStorage(Prefs.modelSpeed) private var modelSpeed = "default"
    @AppStorage(Prefs.instantCommands) private var instantCommands = true
    @AppStorage(Prefs.customInstructions) private var customInstructions = ""

    var body: some View {
        Form {
            ProvidersSection(model: model)
            Section("Planner used by the brain") {
                Picker("Planner", selection: $planner) {
                    ForEach(PlannerMode.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .onChange(of: planner) { _, _ in model.aiSettingsChanged() }
                Picker("Model speed", selection: $modelSpeed) {
                    Text("Default").tag("default")
                    Text("Fastest").tag("fastest")
                }
                .onChange(of: modelSpeed) { _, _ in model.syncSessionConfig() }
                Toggle("Instant local commands (scroll, zoom, tabs, open app without AI)", isOn: $instantCommands)
                    .onChange(of: instantCommands) { _, _ in model.syncSessionConfig() }
                Text("\"Simple commands\" understands a fixed set of phrases (say \"help\") and sends nothing off this Mac. The scripted test planner is not AI: it echoes your instruction so you can try the flow. \"AI provider\" uses the default provider above. Changes (planner, provider, model, key) apply when the brain restarts.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Running brain uses") { Text(runningPlanner).foregroundStyle(.secondary) }
                RestartBrainButton(model: model)
            }
            Section("Custom instructions") {
                TextEditor(text: $customInstructions)
                    .font(.system(size: 12))
                    .frame(height: 68)
                    .onChange(of: customInstructions) { _, _ in model.syncSessionConfig() }
                Text("Optional preferences sent with your prompts (e.g. preferred browser or writing tone). Cannot override Skydrive's safety rules.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Session usage") {
                LabeledContent("Model requests") { Text("\(model.usage.requests)").monospacedDigit() }
                LabeledContent("Instant commands (0 tokens)") { Text("\(model.usage.instantCommands)").monospacedDigit() }
                LabeledContent("Tokens (in / out / total)") {
                    Text("\(model.usage.promptTokens) / \(model.usage.completionTokens) / \(model.usage.totalTokens)").monospacedDigit()
                }
                Button("Reset Usage Counter") { model.resetUsage() }
                    .disabled(model.usage == UsageTotals())
            }
            Section("Voice") {
                Picker("Send after a pause", selection: $speechPause) {
                    Text("Quick (0.8 s)").tag(0.8)
                    Text("Normal (1.6 s)").tag(1.6)
                    Text("Relaxed (2.4 s)").tag(2.4)
                }
                Toggle("Listen for follow-ups after voice requests", isOn: $handsFree)
                    .onChange(of: handsFree) { _, on in if on { speakReplies = false } }
                Text("After you start the microphone, it reopens after each successful reply while the composer is visible. Say “stop listening” or press Esc to end. Spoken replies are disabled to avoid echoes.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Speak replies aloud (on-device voice)", isOn: $speakReplies)
                    .onChange(of: speakReplies) { _, on in if on { handsFree = false } }
                Toggle("If on-device recognition isn't available, use Apple's speech servers", isOn: $voiceAllowServer)
                Text("Press ⌃⇧Space from any app to speak. Pause or press it again to send. In the composer, click the microphone or press ⌘D to start or cancel. Microphone and speech permission are asked the first time you click it. Recognition runs on this Mac when it supports your language (the bar says \"on this Mac\"); otherwise listening is refused unless you allow Apple's servers above, in which case your audio goes to Apple. Audio is never saved.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var runningPlanner: String {
        switch model.brainInfo?.planner {
        case "local": PlannerMode.local.label
        case "scripted": PlannerMode.scripted.label
        case "none": PlannerMode.none.label
        case nil: model.brainInfo == nil ? "Brain not running" : "Unknown"
        case let other? where other.hasPrefix("vision:"): "Real AI (\(other.dropFirst("vision:".count)))"
        case let other?: other
        }
    }
}

private struct SafetySettings: View {
    let model: AppModel
    @AppStorage(Prefs.actionSpeed) private var actionSpeed = ActionSpeed.balanced.rawValue
    @State private var axTrusted = AXIsProcessTrusted() // read only here; prompts only when you turn execution on

    var body: some View {
        Form {
            Section("Autonomy & execution") {
                Toggle("Let Skydrive click and type for you", isOn: Binding(get: { model.executionEnabled }, set: { on in
                    if on, !AXIsProcessTrusted() {
                        // Explicit user action: show the system prompt for Accessibility.
                        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                    }
                    model.setExecutionEnabled(on); axTrusted = AXIsProcessTrusted()
                }))
                Picker("Safety mode", selection: Binding(get: { model.safetyMode }, set: { model.setSafetyMode($0) })) {
                    ForEach(SafetyMode.allCases) { Text($0.label).tag($0) }
                }
                Picker("Action speed", selection: $actionSpeed) {
                    ForEach(ActionSpeed.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .onChange(of: actionSpeed) { model.syncSessionConfig() }
                Text("Sets the pause between steps. Screen checks and confirmations still apply.")
                    .font(.caption).foregroundStyle(.secondary)
                Text(model.safetyMode == .routineAutonomous
                     ? "Routine autonomy (active): opening/closing apps, tabs, browsing, clicking UI elements, typing in fields, scrolling, and copy/paste run automatically. High-impact actions always ask Allow (10 s timeout = cancel)."
                     : "Strict verification: any click or keystroke whose target Accessibility cannot verify also waits for Allow.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Let Skydrive see your screen during a session", isOn: Binding(get: { model.observationEnabled }, set: { model.setObservationEnabled($0) }))
                LabeledContent("Screen Recording permission") {
                    Text(CGPreflightScreenCaptureAccess() ? "Granted" : "Not granted (open permission setup)").foregroundStyle(.secondary)
                }
            }
            Section("Runs automatically (in routine autonomy)") {
                ForEach([
                    "Open and close ordinary applications",
                    "Open/close browser tabs, scroll, switch windows, copy & paste",
                    "Click ordinary buttons, links, menus, and UI controls",
                    "Type into search boxes, address bars, and ordinary form fields",
                ], id: \.self) {
                    Label($0, systemImage: "bolt.shield")
                }
            }
            Section("Emergency stop") {
                Text("Press Esc twice within one second while a session exists, click Stop on the control bar, or choose Emergency Stop from the menu bar. Skydrive stops on this Mac immediately, even if the brain is not responding. A stopped session never resumes by itself; you start a new one.")
            }
            Section("Always asks for confirmation (can't be turned off)") {
                ForEach([
                    "Sending emails, messages, or public posts",
                    "Purchases, payments, and financial transactions",
                    "Deleting files, emptying Trash, or erasing data",
                    "Changing passwords, account security, or privacy settings",
                    "Sharing confidential info externally",
                    "Installing software or running potentially destructive commands",
                ], id: \.self) {
                    Label($0, systemImage: "checkmark.shield")
                }
                Label("Typing into password fields is always refused", systemImage: "xmark.shield")
                Text("Skydrive inspects targets with Accessibility where available. Labels suggested by the AI are treated as untrusted hints.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            AccessRecovery()
            Section("Taking over") {
                Text("While an instruction is running, clicking, scrolling, moving the mouse or typing pauses the session until you press Continue. Skydrive's own clicks and keystrokes are tagged, so they don't count.")
                LabeledContent("Accessibility permission") {
                    Text(axTrusted ? "Granted" : "Not granted (needed to click and type)").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct PrivacySettings: View {
    let model: AppModel
    var body: some View {
        Form {
            Section("Screen") {
                Text("Skydrive captures the display only while a session is active (never while paused or stopped), at most 4 frames a second, 1280 px, JPEG. Its own windows are left out. Local screen checks use memory. Codex temporarily writes a private image for each AI step.")
            }
            Section("Audio") {
                Text("The microphone is on only while the mic button shows a red waveform. Audio goes straight to speech recognition and is never saved; only the recognised text is used, as your instruction. Recognition stays on this Mac unless you allowed Apple's speech servers (Settings › AI › Voice). Spoken replies (if on) use the Mac's built-in voice.")
            }
            Section("Where processing happens") {
                Text("The brain is a local process that only accepts connections from this Mac (127.0.0.1).")
                Text(model.realAIProvider.map { "Now: \($0.label) (\($0.model)) is in use, so your instructions and \(model.streamsScreen ? "about one screen frame a second, for as long as a request runs," : "the current screenshot, for every step,") are sent to \($0.label)." } ??
                        "Now: no cloud AI is selected, so nothing leaves this Mac.")
                    .foregroundStyle(model.isRealAI ? .orange : .secondary)
            }
            Section("What is kept") {
                Text("The conversation in the control bar lives in memory and is gone when you quit. Brain logs are discarded and never contain your instructions. The brain's connection secret is stored in your Keychain.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct AboutSettings: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: AppIcon.image(size: 64))
                    VStack(alignment: .leading) {
                        Text("Zeus Skydrive").font(.title3.weight(.semibold))
                        Text("Version \(version)").foregroundStyle(.secondary)
                    }
                }
            }
            Section("Connection") {
                LabeledContent("Status", value: model.phase.title)
                if let d = model.phase.detail { LabeledContent("Detail", value: d) }
                LabeledContent("Protocol", value: "v\(BrainProtocol.version)")
                if let b = model.brainInfo {
                    LabeledContent("Brain", value: "pid \(b.pid), port \(b.port), \(b.origin == .spawned ? "started by Skydrive" : "already running (adopted)")")
                } else {
                    LabeledContent("Brain", value: "Not running")
                }
            }
            Section("Requirements") {
                LabeledContent("macOS", value: "14 Sonoma or later")
                LabeledContent("Node.js", value: "24 or later (development build)")
            }
        }
        .formStyle(.grouped)
    }

    private var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(v) (\(b))"
    }
}
