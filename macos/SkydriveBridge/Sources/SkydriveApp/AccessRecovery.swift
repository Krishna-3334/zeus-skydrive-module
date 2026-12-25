import SwiftUI
import ApplicationServices

// Adapted from Opensky OldAccess. A reset is explicit, scoped and once per launch.
private enum AccessKind: String, CaseIterable, Identifiable {
    case control = "Accessibility", screen = "ScreenCapture", mic = "Microphone", speech = "SpeechRecognition"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .control: "Device Control"
        case .screen: "Screen Recording"
        case .mic: "Microphone"
        case .speech: "Speech Recognition"
        }
    }
}

struct AccessRecovery: View {
    @MainActor private static var attempted = Set<AccessKind>()
    @State private var pending: AccessKind?
    @State private var busy = false
    @State private var message = ""
    private var identifier: String? {
        guard let id = Bundle.main.bundleIdentifier, ["com.zeus.preview", "com.zeus.skydrive"].contains(id) else { return nil }
        return id
    }
    var body: some View {
        Section("Repair access after a rebuild") {
            Text(Bundle.main.bundleURL.path).textSelection(.enabled)
            Text("If macOS shows access is on but this build is denied, reset only the affected permission. You will need to grant it again.")
            ForEach(AccessKind.allCases) { kind in
                Button("Reset " + kind.label + "…") { pending = kind }
                    .disabled(identifier == nil || busy || Self.attempted.contains(kind))
            }
            if !message.isEmpty { Text(message).textSelection(.enabled) }
        }
        .alert("Reset this permission?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { kind in
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) { reset(kind) }
        } message: { kind in
            Text("Remove " + kind.label + " access for " + (identifier ?? "") + "? Other apps keep their permissions.")
        }
    }
    private func reset(_ kind: AccessKind) {
        guard let id = identifier, !busy, Self.attempted.insert(kind).inserted else { return }
        busy = true
        message = "Resetting " + kind.label + "…"
        Task {
            let ok = await Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                process.arguments = ["reset", kind.rawValue, id]
                do {
                    try process.run()
                    process.waitUntilExit()
                    return process.terminationStatus == 0
                } catch { return false }
            }.value
            busy = false
            message = ok ? "Reset complete. Reopen this app and grant " + kind.label + " when prompted or in Privacy & Security." : "Reset failed. Check Privacy & Security for this app."
        }
    }
}
