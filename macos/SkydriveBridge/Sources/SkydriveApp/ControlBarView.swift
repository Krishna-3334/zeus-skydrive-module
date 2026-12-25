import SwiftUI
import AppKit
import SkydriveAppCore

struct ControlBarView: View {
    let model: AppModel
    let state: BarState
    let voice: VoiceInput
    let openSettings: () -> Void
    let onStop: () -> Void
    let onMinimize: () -> Void
    let onHeight: (CGFloat) -> Void

    @State private var hovering = false
    @State private var resumeVoice = false
    @State private var draft = ""
    @State private var transcriptHeight: CGFloat = 0
    /// The user's choice for the details card; nil = automatic (open when there is something to read).
    @State private var detailsChoice: Bool?
    @FocusState private var inputFocused: Bool

    private var compact: Bool {
        (model.isLocalPlanner || model.isRealAI) && model.phase == .ready && state.composerOpen && draft.isEmpty && !inputFocused && !showsDetail && model.pendingConfirmation == nil
    }

    var body: some View {
        VStack(spacing: 8) {
            if !compact {
            blossom
                .frame(maxWidth: 360)
                .overlay(alignment: .trailing) {
                    if hovering {
                        BarIconButton(symbol: "xmark", help: model.canStop || voice.state.isBusy ? "Stop Skydrive and Hide Composer" : "Hide Composer", enabled: true, action: onMinimize)
                            .background(.black.opacity(0.7), in: Circle())
                    }
                }
            statusPill
            }
            // Approval always comes right under the status, whether or not details are open.
            if let pc = model.pendingConfirmation {
                ConfirmationCard(pc: pc, allow: { model.confirmPending() }, deny: { model.denyPending() })
                    .modifier(DarkGlass(radius: 18))
            }
            if state.composerOpen { composer }
            if !compact || model.isRealAI { disclosure }
            if showsDetail { detail.modifier(DarkGlass(radius: 18)) }
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 22) // room for the shadow
        .background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
        .frame(width: ControlBarController.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .onPreferenceChange(HeightKey.self) { h in MainActor.assumeIsolated { onHeight(h) } }
        .environment(\.colorScheme, .dark)
        .onHover { hovering = $0 }
        .onChange(of: state.visible) { _, visible in
            if !visible { hovering = false; resumeVoice = false }
        }
        .onChange(of: model.phase) { _, phase in
            guard resumeVoice, phase != .paused else { return }
            resumeVoice = false
            if phase == .active, state.visible, model.canType, !voice.state.isBusy { voice.toggle() }
        }
        .onChange(of: state.composerOpen) { _, open in if !open { voice.cancel() } }
        .onChange(of: state.focusRequests) { state.composerOpen = true; inputFocused = true }
        .onChange(of: model.transcript.count) { detailsChoice = nil }
    }

    // MARK: Blossom and status pill

    private var blossom: some View {
        Button {
            state.composerOpen.toggle()
            if state.composerOpen { inputFocused = true }
        } label: {
            BlossomView(size: 56, spinning: isWorking, dimmed: !model.linkUp).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(state.composerOpen ? "Hide the text field" : "Type a request")
        .accessibilityLabel("Skydrive, \(model.phase.title)")
        .accessibilityHint(state.composerOpen ? "Hides the text field" : "Shows the text field")
        .contextMenu {
            Button("Settings…") { openSettings() }
            Button(model.canStop || voice.state.isBusy ? "Stop Skydrive and Hide Composer" : "Hide Composer") { onMinimize() }
        }
    }

    private var isWorking: Bool {
        switch model.phase {
        case .active: model.activity != nil && model.pendingConfirmation == nil
        case .starting, .connecting, .reconnecting: true
        default: false
        }
    }

    private var statusPill: some View {
        HStack(spacing: 8) {
            Circle().fill(statusColor).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(model.statusLine)
                .font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                .lineLimit(1).truncationMode(.tail)
                .help(model.statusLine)
            if model.captureStatus?.hasPrefix("Watching") == true {
                Image(systemName: "eye").font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                    .help("Watching your screen").accessibilityLabel("Watching your screen")
            }
            primaryButton
            if model.canStop { StopButton { onStop() } }
            BarIconButton(symbol: showsDetail ? "chevron.up" : "chevron.down", help: showsDetail ? "Hide details" : "Show details", enabled: true) {
                detailsChoice = !showsDetail
            }
        }
        .padding(.leading, 14).padding(.trailing, 6)
        .frame(height: 40)
        .modifier(DarkGlass(radius: 20))
        .frame(maxWidth: 404)
    }

    private var statusColor: Color {
        if model.pendingConfirmation != nil { return .yellow }
        switch model.phase {
        case .ready: return .green
        case .active: return Color(red: 0.35, green: 0.62, blue: 1.0)
        case .paused: return .yellow
        case .reconnecting, .connecting, .starting: return .orange
        case .stopped, .error: return .red
        case .disconnected: return .gray
        }
    }

    // MARK: Composer (text mode)

    private func switchInput() {
        if voice.state.isBusy || voice.awaitingFollowUp || resumeVoice {
            resumeVoice = false
            voice.cancel()
            inputFocused = true
        } else if model.canResume && model.pendingConfirmation == nil {
            resumeVoice = true
            model.resume()
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                resumeVoice = false
            }
        } else if model.canType {
            inputFocused = false
            voice.toggle()
        }
    }

    private func sendDraft() {
        if model.send(draft) {
            draft = ""
            inputFocused = false
        }
    }

    private var composer: some View {
        HStack(spacing: 8) {
            if compact {
                if hovering {
                    BarIconButton(symbol: "xmark", help: "Hide Composer", enabled: true, action: onMinimize)
                } else {
                    BlossomView(size: 24, spinning: false, dimmed: false)
                }
            }
            TextField("", text: $draft, prompt: Text(placeholder).foregroundStyle(.white.opacity(0.6)))
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .foregroundStyle(.white)
                .focused($inputFocused)
                .disabled(!model.canType)
                .accessibilityLabel("Control computer")
                .onSubmit { sendDraft() }
                .onChange(of: draft) { _, new in if !new.isEmpty, voice.state.isBusy || voice.awaitingFollowUp { voice.cancel() } } // typing switches from voice to text
            if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                BarIconButton(symbol: "arrow.up.circle.fill", help: "Send request", enabled: model.canType && !voice.state.isBusy) { sendDraft() }
            }
            BarIconButton(symbol: voice.state.isBusy ? "waveform" : (voice.awaitingFollowUp ? "mic.badge.plus" : "mic.fill"),
                          help: voice.state.isBusy || voice.awaitingFollowUp || resumeVoice ? "Switch to typing and discard unsent speech (⌘D)" : "Speak an instruction (⌘D)",
                          tint: voice.state.isBusy ? .red : .white,
                          enabled: model.canType || voice.state.isBusy || (model.canResume && model.pendingConfirmation == nil)) { switchInput() }
                .keyboardShortcut("d", modifiers: .command)
        }
        .padding(.leading, 18).padding(.trailing, 8)
        .frame(width: compact ? 246 : 360, height: compact ? 36 : 46)
        .modifier(DarkGlass(radius: compact ? 18 : 23))
        .animation(.easeOut(duration: 0.18), value: compact)
    }

    private var placeholder: String {
        switch model.phase {
        case .ready, .active: "Control computer"
        case .paused: "Paused. Press Continue to go on"
        case .stopped: model.linkUp ? "Control computer" : "Stopped"
        case .starting, .connecting: "Starting…"
        case .reconnecting: "Waiting for the brain…"
        case .disconnected, .error: "The brain is unavailable"
        }
    }

    /// Who handles requests. Always visible, so it is never a surprise that screenshots leave the Mac.
    @ViewBuilder private var disclosure: some View {
        if model.isRealAI {
            note("\(model.realAIProvider?.label ?? "AI") · real AI · \(model.streamsScreen ? "your screen is streamed to" : "screenshots go to") this provider", .blue)
        } else if model.isLocalPlanner {
            note("Local commands · no AI · say “help”", .green)
        } else if model.isScriptedPlanner {
            note("Scripted test planner · not AI", .yellow)
        }
    }
    private func note(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 5, height: 5).accessibilityHidden(true)
            Text(text).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.white.opacity(0.85))
        }
        .padding(.horizontal, 9).padding(.vertical, 3)
        .background(Capsule().fill(.black.opacity(0.6)))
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
            PillButton(title: "Continue", symbol: "play.fill", prominent: true, enabled: model.canResume && model.pendingConfirmation == nil) { model.resume() }
                .keyboardShortcut(.return, modifiers: [])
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

    /// Problems and voice always show. Otherwise: the user's choice, or automatically when there is something to read.
    private var showsDetail: Bool {
        if banner != nil || voice.awaitingFollowUp || voice.state != .idle || (model.captureStatus.map { !$0.hasPrefix("Watching") } ?? false) { return true }
        return detailsChoice ?? model.hasSomethingToRead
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
            if voice.awaitingFollowUp {
                Button("Mic will reopen after reply · Cancel") { voice.cancel() }
                    .font(.caption).buttonStyle(.plain).foregroundStyle(.yellow)
            }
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
            if let ms = model.firstActionMs {
                Text("Time to first action  " + (ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms)/1000)))
                    .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    .help("From sending the request to starting the first input, including any approval time.")
            }
            HStack(spacing: 8) {
                if model.usage.totalTokens > 0 || model.usage.instantCommands > 0 {
                    let parts = [
                        model.usage.totalTokens > 0 ? "\(model.usage.totalTokens) tok" : nil,
                        model.usage.instantCommands > 0 ? "\(model.usage.instantCommands) instant" : nil,
                    ].compactMap { $0 }.joined(separator: " · ")
                    Text(parts)
                        .font(.system(size: 10)).monospacedDigit()
                        .foregroundStyle(.white.opacity(0.45))
                }
                Spacer()
                if model.activeAnnotationCount > 0 {
                    Button("Clear drawings (\(model.activeAnnotationCount))") { model.clearOverlayAnnotations() }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.blue.opacity(0.9))
                }
                if !model.transcript.isEmpty {
                    Button("Clear") { model.clearTranscript() }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                }
                BarIconButton(symbol: "gearshape.fill", help: "Settings", enabled: true) { openSettings() }
                BarIconButton(symbol: "xmark", help: "Hide (⇧Space to show)", enabled: true) { onMinimize() }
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

/// Stop is always a labelled red button, never an icon alone.
struct StopButton: View {
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Label("Stop", systemImage: "stop.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12).frame(height: 28)
                .background(Capsule().fill(Color(red: 0.84, green: 0.16, blue: 0.18).opacity(hover ? 1 : 0.92)))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hover = $0 }
        .help("Stop the session (Esc twice)")
        .accessibilityLabel("Stop the session")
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
            .fixedSize()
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
                Text((item.done && item.text.isEmpty ? item.footnote ?? "" : item.text) + (item.done ? "" : " ▍"))
                    .font(.system(size: 13)).foregroundStyle(.white).textSelection(.enabled)
                if !item.text.isEmpty, let f = item.footnote { Text(f).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6)) }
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
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(.yellow)
            Text(pc.summary).font(.system(size: 13)).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
            Text(pc.reasons.joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
            HStack {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text("Cancels in \(max(0, Int(pc.deadline.timeIntervalSince(ctx.date).rounded(.up)))) s")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.75)).monospacedDigit()
                }
                Spacer()
                PillButton(title: "Don’t Allow", symbol: nil, enabled: true, action: deny)
                PillButton(title: "Allow", symbol: "checkmark", prominent: true, enabled: true, action: allow)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.yellow.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.yellow.opacity(0.6), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Approval needed")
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
