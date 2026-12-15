import SwiftUI
import AppKit
import SkydriveAppCore

struct ControlBarView: View {
    let model: AppModel
    let state: BarState
    let voice: VoiceInput
    let openSettings: () -> Void
    let onHeight: (CGFloat) -> Void

    @State private var draft = ""
    @State private var transcriptHeight: CGFloat = 0
    @FocusState private var inputFocused: Bool

    var body: some View {
        card
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .padding(.bottom, 26) // room for the shadow
            .background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
            .frame(width: ControlBarController.width)
            .frame(maxHeight: .infinity, alignment: .top)
            .onPreferenceChange(HeightKey.self) { h in MainActor.assumeIsolated { onHeight(h) } }
            .environment(\.colorScheme, .dark)
            .onChange(of: state.focusRequests) { inputFocused = true }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            barRow
            if showsDetail {
                Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
                detail
            }
        }
        .background {
            ZStack {
                VisualEffectBackground()
                Color.black.opacity(0.28)
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.13), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.38), radius: 14, y: 7)
        .animation(.easeOut(duration: 0.18), value: showsDetail)
    }

    // MARK: Bar row

    private var barRow: some View {
        HStack(spacing: 10) {
            StatusIndicator(phase: model.phase)
                .help(model.phase.detail ?? model.phase.title)
            TextField(placeholder, text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .focused($inputFocused)
                .disabled(!model.canType)
                .onSubmit { if model.send(draft) { draft = "" } }
                .onChange(of: draft) { _, new in if !new.isEmpty, voice.state.isBusy { voice.cancel() } } // typing switches from voice to text
                .frame(maxWidth: .infinity)
            BarIconButton(symbol: voice.state.isBusy ? "waveform" : "mic.fill",
                          help: voice.state.isListening ? "Listening. Click to send what you said (Esc cancels)" : "Speak an instruction (click to start)",
                          tint: voice.state.isBusy ? .red : .white,
                          enabled: model.canType || voice.state.isBusy) { voice.toggle() }
            primaryButton
            BarIconButton(symbol: "stop.fill", help: "Stop the session (Esc twice)", tint: .red, enabled: model.canStop) { model.stop() }
            BarIconButton(symbol: "gearshape.fill", help: "Settings", enabled: true) { openSettings() }
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: 52)
    }

    private var placeholder: String {
        switch model.phase {
        case .ready: "Ask Skydrive to do something…"
        case .active: "Add an instruction…"
        case .paused: "Paused. Press Continue to go on"
        case .stopped: model.linkUp ? "Type to start a new session" : "Stopped"
        case .starting, .connecting: "Starting the brain…"
        case .reconnecting: "Waiting for the brain…"
        case .disconnected, .error: "The brain is unavailable"
        }
    }

    @ViewBuilder private var primaryButton: some View {
        switch model.phase {
        case .starting, .connecting, .reconnecting:
            PillButton(title: "Connecting", symbol: nil, busy: true, enabled: false) {}
        case .ready:
            PillButton(title: "Start", symbol: "play.fill", enabled: model.canStartSession) { model.startSession() }
        case .active:
            PillButton(title: "Pause", symbol: "pause.fill", enabled: model.canPause) { model.pause() }
        case .paused:
            PillButton(title: "Continue", symbol: "play.fill", prominent: true, enabled: model.canResume) { model.resume() }
        case .stopped:
            if model.linkUp {
                PillButton(title: "New session", symbol: "arrow.clockwise", enabled: model.canStartSession) { model.startSession() }
            } else {
                PillButton(title: "Retry", symbol: "arrow.clockwise", enabled: true) { model.startBrain() }
            }
        case .disconnected, .error:
            PillButton(title: "Retry", symbol: "arrow.clockwise", enabled: true) { model.startBrain() }
        }
    }

    // MARK: Detail area

    private var banner: (String, Color)? {
        switch model.phase {
        case .stopped(let r):
            return (model.facts.local == .halted ? "\(r). Nothing continues until you start a new session." : r, .red)
        case .error(let r): return (r, .red)
        case .disconnected(let r?): return (r, .orange)
        case .reconnecting(let n): return ("Lost the brain. Reconnecting (attempt \(n))… Execution is paused.", .orange)
        default: return nil
        }
    }

    private var showsDetail: Bool {
        banner != nil || !model.transcript.isEmpty || model.activity != nil || model.pendingConfirmation != nil || model.captureStatus != nil
            || voice.state != .idle
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let (text, color) = banner {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(color)
                    Text(text).foregroundStyle(.white.opacity(0.9))
                }
                .font(.system(size: 12, weight: .medium))
            }
            if let pc = model.pendingConfirmation { ConfirmationCard(pc: pc, allow: { model.confirmPending() }, deny: { model.denyPending() }) }
            VoiceStatusLine(voice: voice)
            if let cs = model.captureStatus {
                Label(cs, systemImage: cs.hasPrefix("Watching") ? "eye" : "eye.slash")
                    .font(.system(size: 11)).foregroundStyle(cs.hasPrefix("Watching") ? .white.opacity(0.55) : .orange)
            }
            if !model.transcript.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(model.transcript) { TranscriptRow(item: $0).id($0.id) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(GeometryReader { g in Color.clear.preference(key: TranscriptHeightKey.self, value: g.size.height) })
                    }
                    .scrollIndicators(.never)
                    .frame(height: min(transcriptHeight, 240))
                    .onPreferenceChange(TranscriptHeightKey.self) { h in MainActor.assumeIsolated { transcriptHeight = h } }
                    .onChange(of: model.transcript.last?.text) { if let id = model.transcript.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
                    .onChange(of: model.transcript.count) { if let id = model.transcript.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
            HStack(spacing: 8) {
                if let a = model.activity {
                    ProgressView().controlSize(.mini)
                    Text(a.capitalized + "…").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                }
                if model.isRealAI {
                    Text("\(model.realAIProvider?.label ?? "AI") · real AI · screenshots go to this provider")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(.blue.opacity(0.2)))
                        .foregroundStyle(.white.opacity(0.85))
                }
                if model.isScriptedPlanner {
                    Text("Scripted test planner · not AI")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(.yellow.opacity(0.18)))
                        .foregroundStyle(.yellow.opacity(0.9))
                }
                Spacer()
                if !model.transcript.isEmpty {
                    Button("Clear") { model.clearTranscript() }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.white.opacity(0.5))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

// MARK: - Pieces

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct TranscriptHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct StatusIndicator: View {
    let phase: AppPhase
    @State private var pulse = false

    var color: Color {
        switch phase {
        case .ready: .green
        case .active: Color(red: 0.35, green: 0.62, blue: 1.0)
        case .paused: .yellow
        case .reconnecting, .connecting, .starting: .orange
        case .stopped, .error: .red
        case .disconnected: .gray
        }
    }
    var pulsing: Bool {
        switch phase { case .active, .connecting, .starting, .reconnecting: true; default: false }
    }

    var body: some View {
        HStack(spacing: 7) {
            ZStack {
                Circle().fill(color.opacity(0.35)).frame(width: 14, height: 14)
                    .scaleEffect(pulsing && pulse ? 1.0 : 0.5).opacity(pulsing && pulse ? 0 : 0.9)
                Circle().fill(color).frame(width: 8, height: 8)
            }
            .frame(width: 14, height: 14)
            Text(phase.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
        }
        .frame(width: 112, alignment: .leading)
        .onAppear { withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) { pulse = true } }
    }
}

struct BarIconButton: View {
    let symbol: String
    let help: String
    var tint: Color = .white
    let enabled: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(enabled ? tint.opacity(0.9) : .white.opacity(0.25))
                .frame(width: 28, height: 28)
                .background(Circle().fill(.white.opacity(hover && enabled ? 0.14 : 0.06)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(help)
        .onHover { hover = $0 }
        .accessibilityLabel(help)
    }
}

struct PillButton: View {
    let title: String
    let symbol: String?
    var busy = false
    var prominent = false
    let enabled: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if busy { ProgressView().controlSize(.mini) }
                if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .bold)) }
                if !title.isEmpty { Text(title).font(.system(size: 12, weight: .semibold)) }
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
            .foregroundStyle(prominent ? .black : .white.opacity(enabled || busy ? 0.95 : 0.35))
            .background(Capsule().fill(prominent ? AnyShapeStyle(.white.opacity(hover ? 1 : 0.9))
                                                 : AnyShapeStyle(.white.opacity(hover && enabled ? 0.18 : 0.1))))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

struct TranscriptRow: View {
    let item: TranscriptItem

    var body: some View {
        switch item.kind {
        case .user:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "person.fill").font(.system(size: 9)).foregroundStyle(.white.opacity(0.4))
                Text(item.text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).textSelection(.enabled)
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 3) {
                Text(item.text + (item.done ? "" : " ▍"))
                    .font(.system(size: 13)).foregroundStyle(.white).textSelection(.enabled)
                if let f = item.footnote { Text(f).font(.system(size: 10)).foregroundStyle(.white.opacity(0.4)) }
            }
        case .notice:
            Label(item.text, systemImage: "info.circle").font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
        case .error:
            Label(item.text, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.orange)
        case .proposal:
            VStack(alignment: .leading, spacing: 3) {
                Label(item.text, systemImage: "cursorarrow.click.2").font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                if let f = item.footnote { Text(f).font(.system(size: 10)).foregroundStyle(.yellow.opacity(0.8)) }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(.yellow.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.yellow.opacity(0.25), lineWidth: 0.5))
        }
    }
}

struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Review pause before a sensitive or unverified action. No keyboard default for Allow; times out to "not allowed".
struct ConfirmationCard: View {
    let pc: PendingConfirmation
    let allow: () -> Void
    let deny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Allow Skydrive to do this?", systemImage: "hand.raised.fill")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.yellow)
            Text(pc.summary).font(.system(size: 12)).foregroundStyle(.white)
            Text(pc.reasons.joined(separator: " · ")).font(.system(size: 10)).foregroundStyle(.white.opacity(0.55))
            HStack {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text("Cancels in \(max(0, Int(pc.deadline.timeIntervalSince(ctx.date).rounded(.up)))) s")
                        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5)).monospacedDigit()
                }
                Spacer()
                PillButton(title: "Don’t Allow", symbol: nil, enabled: true, action: deny)
                PillButton(title: "Allow", symbol: "checkmark", prominent: true, enabled: true, action: allow)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(.yellow.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.yellow.opacity(0.35), lineWidth: 0.6))
    }
}

/// Microphone status: listening indicator with live partial text, where recognition happens, or why it stopped.
private struct VoiceStatusLine: View {
    let voice: VoiceInput
    var body: some View {
        switch voice.state {
        case .idle: EmptyView()
        case .requestingPermission:
            Label("Asking for microphone and speech permission…", systemImage: "mic").font(.caption).foregroundStyle(.secondary)
        case .listening(let p), .finishing(let p):
            HStack(spacing: 6) {
                Image(systemName: "waveform").foregroundStyle(.red).symbolEffect(.variableColor.iterative, isActive: voice.state.isListening)
                Text(p.isEmpty ? (voice.state.isListening ? "Listening…" : "Finishing…") : p).lineLimit(2).foregroundStyle(.white)
                Spacer()
                Text(voice.onDevice ? "on this Mac" : "via Apple's servers").font(.caption2).foregroundStyle(.secondary)
            }.font(.callout)
        case .failed(let why):
            Label(why, systemImage: "mic.slash").font(.caption).foregroundStyle(.orange)
        }
    }
}
