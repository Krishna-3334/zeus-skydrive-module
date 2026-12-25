import SwiftUI
import AppKit
import ApplicationServices
import AVFoundation
import Speech
import SkydriveCapture

/// Required permissions are shown on launch. Voice permissions are opt-in.
/// Only macOS can grant them: this shows its prompts and the current state.
enum AppPermission: String, CaseIterable, Identifiable {
    case speech, microphone, screen, control
    enum Status { case granted, notAsked, denied }

    var id: String { rawValue }
    var label: String {
        switch self {
        case .speech: "Speech Recognition"
        case .microphone: "Microphone"
        case .screen: "Screen Recording"
        case .control: "Accessibility"
        }
    }
    var why: String {
        switch self {
        case .speech: "Turns what you say into an instruction"
        case .microphone: "Hears you while the microphone button is on"
        case .screen: "Sees your screen during a session"
        case .control: "Clicks and types for you"
        }
    }
    /// Skydrive can't do its job without these; voice is optional.
    var required: Bool { self == .screen || self == .control }

    var status: Status {
        switch self {
        case .speech: Self.map(SFSpeechRecognizer.authorizationStatus().rawValue, granted: SFSpeechRecognizerAuthorizationStatus.authorized.rawValue, notAsked: SFSpeechRecognizerAuthorizationStatus.notDetermined.rawValue)
        case .microphone: Self.map(AVCaptureDevice.authorizationStatus(for: .audio).rawValue, granted: AVAuthorizationStatus.authorized.rawValue, notAsked: AVAuthorizationStatus.notDetermined.rawValue)
        case .screen: ScreenCapturer.hasPermission ? .granted : .denied
        case .control: AXIsProcessTrusted() ? .granted : .denied
        }
    }
    private static func map(_ v: Int, granted: Int, notAsked: Int) -> Status { v == granted ? .granted : v == notAsked ? .notAsked : .denied }

    /// Shows the macOS prompt. Speech and microphone wait for the answer; the other two are switched on in System Settings.
    func request() async {
        switch self {
        case .speech: await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { @Sendable _ in c.resume() } }
        case .microphone: _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .screen: ScreenCapturer.requestPermission()
        case .control: _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
    }

    var settingsURL: URL {
        let pane = switch self {
        case .speech: "Privacy_SpeechRecognition"
        case .microphone: "Privacy_Microphone"
        case .screen: "Privacy_ScreenCapture"
        case .control: "Privacy_Accessibility"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)!
    }

    /// Only missing screen or control access should interrupt launch.
    static func needsSetup(_ status: (AppPermission) -> Status) -> Bool {
        allCases.contains { p in
            let s = status(p)
            return p.required && s != .granted
        }
    }
}

@MainActor
final class PermissionSetupController {
    private var window: NSWindow?
    private let openSettings: () -> Void
    init(openSettings: @escaping () -> Void) { self.openSettings = openSettings }

    func showIfNeeded() {
        guard AppPermission.needsSetup({ $0.status }) else { return }
        show()

    }

    func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: PermissionSetupView(openRepair: openSettings, close: { [weak self] in self?.window?.close() })))
            w.title = "Set Up Zeus Skydrive"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct PermissionSetupView: View {
    let openRepair: () -> Void
    let close: () -> Void
    @State private var status: [AppPermission: AppPermission.Status] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Set up screen access and control for this copy of Zeus.").font(.headline)
            ForEach(AppPermission.allCases) { p in
                HStack {
                    Image(systemName: status[p] == .granted ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(status[p] == .granted ? Color.green : Color.secondary)
                        .accessibilityLabel(status[p] == .granted ? "Allowed" : "Not allowed")
                    VStack(alignment: .leading) {
                        Text(p.label + (p.required ? "" : " (optional)"))
                        Text(p.why).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if status[p] != .granted {
                        if status[p] == .notAsked {
                            Button("Allow…") { Task { await p.request() } }
                        } else {
                            Button("Open System Settings") {
                                Task {
                                    if p.required { await p.request() }
                                    NSWorkspace.shared.open(p.settingsURL)
                                }
                            }
                        }
                    }
                }
            }
            Button("Show this app in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            }
            Text("Use this copy in System Settings. After granting access, quit and reopen Zeus. If the switches are on but access still fails, see Settings › Safety › Repair access after a rebuild.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Skydrive Settings…", action: openRepair)
                Spacer()
                Button("Quit Skydrive") { NSApp.terminate(nil) }
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .task {
            while !Task.isCancelled {
                status = Dictionary(uniqueKeysWithValues: AppPermission.allCases.map { ($0, $0.status) })
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
