import SwiftUI
import AppKit
import ApplicationServices
import ServiceManagement
import SkydriveAppCore
import SkydriveProtocol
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
            }
            Section("Control bar") {
                Toggle("Show the control bar when Skydrive opens", isOn: $showBar)
                Toggle("Control bar visible now", isOn: Binding(get: { bar.visible }, set: { if $0 != bar.visible { actions.toggleBar() } }))
                Picker("Position", selection: $position) {
                    ForEach(BarAnchor.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .onChange(of: position) { actions.repositionBar() }
                LabeledContent("Show or hide") {
                    Text(actions.hotKeys.toggleRegistered ? "⌃Space" : "⌃Space unavailable (taken by macOS or another app)")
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
    @AppStorage(Prefs.planner) private var planner = PlannerMode.none.rawValue
    @AppStorage(Prefs.speakReplies) private var speakReplies = false
    @AppStorage("voiceAllowServer") private var voiceAllowServer = false

    var body: some View {
        Form {
            ProvidersSection(onChange: {})
            Section("Planner used by the brain") {
                Picker("Planner", selection: $planner) {
                    ForEach(PlannerMode.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Text("The scripted test planner is not AI: it echoes your instruction so you can try the flow. \"AI provider\" uses the default provider above. Changes (planner, provider, model, key) apply when the brain restarts.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Running brain uses") { Text(runningPlanner).foregroundStyle(.secondary) }
                Button("Restart Brain") { model.startBrain() }
            }
            Section("Voice") {
                Toggle("Speak replies aloud (on-device voice)", isOn: $speakReplies)
                Toggle("If on-device recognition isn't available, use Apple's speech servers", isOn: $voiceAllowServer)
                Text("Click the microphone, speak, then click it again to send. Microphone and speech permission are asked the first time you click it. Recognition runs on this Mac when it supports your language (the bar says \"on this Mac\"); otherwise listening is refused unless you allow Apple's servers above, in which case your audio goes to Apple. Audio is never saved.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var runningPlanner: String {
        switch model.brainInfo?.planner {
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
    @State private var axTrusted = AXIsProcessTrusted() // read only here; prompts only when you turn execution on

    var body: some View {
        Form {
            Section("Acting on your Mac") {
                Toggle("Let Skydrive click and type for you", isOn: Binding(get: { model.executionEnabled }, set: { on in
                    if on, !AXIsProcessTrusted() {
                        // Explicit user action: show the system prompt for Accessibility.
                        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                    }
                    model.setExecutionEnabled(on); axTrusted = AXIsProcessTrusted()
                }))
                Text("Off: proposed actions are only shown. On: actions Skydrive's own checks allow run right away; everything sensitive or unverified waits for your Allow (cancelled after 10 s). Moving the mouse or typing while Skydrive works pauses it.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Let Skydrive see your screen during a session", isOn: Binding(get: { model.observationEnabled }, set: { model.setObservationEnabled($0) }))
                LabeledContent("Screen Recording permission") {
                    Text(CGPreflightScreenCaptureAccess() ? "Granted" : "Not granted (asked when a session starts)").foregroundStyle(.secondary)
                }
            }
            Section("Emergency stop") {
                Text("Press Esc twice within one second while a session exists, click Stop on the control bar, or choose Emergency Stop from the menu bar. Skydrive stops on this Mac immediately, even if the brain is not responding. A stopped session never resumes by itself; you start a new one.")
            }
            Section("Always asks for confirmation (can't be turned off)") {
                ForEach(["Sending messages or email", "Deleting files or emptying the Trash", "Purchases and payments",
                         "Submitting forms", "Any click or keystroke whose target Skydrive can't verify itself"], id: \.self) {
                    Label($0, systemImage: "checkmark.shield")
                }
                Label("Typing into password fields is refused", systemImage: "xmark.shield")
                Text("Skydrive checks targets with its own Accessibility lookup. Labels suggested by the AI are treated as untrusted hints.")
                    .font(.caption).foregroundStyle(.secondary)
            }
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
                Text("Skydrive captures the display only while a session is active (never while paused or stopped), at most 4 frames a second, 1280 px, JPEG. Its own windows are left out. Frames live in memory and are never written to disk.")
            }
            Section("Audio") {
                Text("The microphone is on only while the mic button shows a red waveform. Audio goes straight to speech recognition and is never saved; only the recognised text is used, as your instruction. Recognition stays on this Mac unless you allowed Apple's speech servers (Settings › AI › Voice). Spoken replies (if on) use the Mac's built-in voice.")
            }
            Section("Where processing happens") {
                Text("The brain is a local process that only accepts connections from this Mac (127.0.0.1).")
                Text(model.realAIProvider.map { "Now: \($0.label) (\($0.model)) is in use, so your instructions and the current screenshot are sent to \($0.label) for every step." } ??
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
