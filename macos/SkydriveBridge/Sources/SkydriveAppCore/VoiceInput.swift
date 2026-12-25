import Foundation
import Observation

/// What the microphone is doing, for the control bar. Nothing is recorded or kept: audio buffers go straight to the
/// recognizer and are dropped; only the final text is used, as an instruction.
public enum VoiceState: Equatable, Sendable {
    case idle
    case requestingPermission
    case listening(partial: String)
    case finishing(partial: String)
    case failed(String)

    public var isListening: Bool { if case .listening = self { return true }; return false }
    public var isBusy: Bool {
        switch self { case .requestingPermission, .listening, .finishing: return true; default: return false }
    }
}

/// The speech recognizer behind VoiceInput. Real: Apple Speech + AVAudioEngine (app target). Tests: a fake.
public protocol SpeechEngine: AnyObject {
    /// Ask for microphone + speech permission (prompts only the first time). `done(nil)` = allowed, else why not.
    func authorize(_ done: @escaping @Sendable (String?) -> Void)
    /// Start listening. Callbacks may arrive on any thread.
    func start(onPartial: @escaping @Sendable (String) -> Void,
               onFinal: @escaping @Sendable (String) -> Void,
               onError: @escaping @Sendable (String) -> Void) throws
    /// Stop the microphone and let the recognizer deliver its final text.
    func finish()
    /// Stop everything; no final text is delivered.
    func cancel()
    /// True only when the recognizer was configured to keep audio on this Mac (requiresOnDeviceRecognition honoured).
    var onDevice: Bool { get }
}

/// Voice input: press the mic and speak. It sends after a short pause in speech, or at once when the mic is pressed again.
/// Esc, Stop, Pause or losing the brain cancels listening without sending anything.
@MainActor @Observable
public final class VoiceInput {
    public private(set) var state: VoiceState = .idle
    public private(set) var onDevice = false
    public private(set) var awaitingFollowUp = false
    @ObservationIgnored public var allowsFollowUp: () -> Bool = { false }
    @ObservationIgnored public var beforeListening: () -> Void = {}
    // A manual mic gesture starts a chain. Only the completion of a voice
    // request may continue it. Never open the microphone on a typed reply.
    public func replyEnded(success: Bool) {
        guard awaitingFollowUp else { return }
        awaitingFollowUp = false
        guard success, state == .idle, allowsFollowUp(), canSend() else { return }
        start()
    }
    @ObservationIgnored public var onTranscript: ((String) -> Void)?
    /// Whether an instruction could be sent right now (the app passes model.canType).
    @ObservationIgnored public var canSend: () -> Bool = { true }
    @ObservationIgnored public var maxListen: TimeInterval = 60
    /// Send by itself after this much silence following speech. nil = only when the mic is pressed again.
    @ObservationIgnored public var sendAfterSilence: TimeInterval? = 1.6
    @ObservationIgnored private var silenceTimer: Task<Void, Never>?
    @ObservationIgnored private let engine: SpeechEngine
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var limitTimer: Task<Void, Never>?

    public init(engine: SpeechEngine) { self.engine = engine }

    /// The mic button.
    public func toggle() {
        if awaitingFollowUp { cancel(); return }
        switch state {
        case .idle, .failed: start()
        case .listening(let p): finish(p)
        case .requestingPermission, .finishing: break
        }
    }

    /// Cancel without sending (Esc, Stop, Pause, disconnect, or the user switching to typing).
    public func cancel() {
        awaitingFollowUp = false
        silenceTimer?.cancel(); silenceTimer = nil
        guard state.isBusy else { if case .failed = state { state = .idle }; return }
        generation += 1
        limitTimer?.cancel(); limitTimer = nil
        engine.cancel()
        state = .idle
    }

    private func start() {
        guard canSend() else { state = .failed("Connect to the brain first, then try the microphone again."); return }
        generation += 1
        let gen = generation
        beforeListening()
        state = .requestingPermission
        engine.authorize { [weak self] problem in
            Task { @MainActor in self?.authorized(problem, gen) }
        }
    }

    private func authorized(_ problem: String?, _ gen: Int) {
        guard gen == generation, state == .requestingPermission else { return }
        if let problem { state = .failed(problem); return }
        guard canSend() else { cancel(); return }
        do {
            try engine.start(
                onPartial: { [weak self] t in Task { @MainActor in self?.partial(t, gen) } },
                onFinal: { [weak self] t in Task { @MainActor in self?.final(t, gen) } },
                onError: { [weak self] e in Task { @MainActor in self?.failed(e, gen) } })
        } catch {
            engine.cancel()
            state = .failed("Couldn't start listening: \(error.localizedDescription)"); return
        }
        onDevice = engine.onDevice
        state = .listening(partial: "")
        let limit = maxListen
        limitTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled, let self, gen == self.generation, case .listening(let p) = self.state else { return }
            self.finish(p)
        }
    }

    private func finish(_ partial: String) {
        limitTimer?.cancel(); limitTimer = nil
        silenceTimer?.cancel(); silenceTimer = nil
        state = .finishing(partial: partial)
        engine.finish()
        // A recognizer can go silent after endAudio. Never send an
        // unconfirmed partial on timeout.
        let gen = generation
        limitTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.generation == gen, case .finishing = self.state else { return }
            self.cancel()
            self.state = .failed("Speech recognition timed out. Nothing sent.")
        }
    }

    private func partial(_ text: String, _ gen: Int) {
        guard gen == generation else { return }
        switch state {
        case .listening:
            state = .listening(partial: text)
            restartSilenceTimer(gen, heard: text)
        case .finishing: state = .finishing(partial: text)
        default: break
        }
    }

    /// Every new partial means the user is still talking, so the wait starts over.
    private func restartSilenceTimer(_ gen: Int, heard: String) {
        silenceTimer?.cancel()
        guard let wait = sendAfterSilence, !heard.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        silenceTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self, gen == self.generation, case .listening(let p) = self.state else { return }
            self.finish(p)
        }
    }

    private func final(_ text: String, _ gen: Int) {
        guard gen == generation, state.isBusy, state != .requestingPermission else { return }
        limitTimer?.cancel(); limitTimer = nil
        generation += 1
        engine.cancel()
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { state = .failed("Didn't catch that. Try again."); return }
        guard canSend() else { state = .failed("Not sent: Skydrive isn't connected."); return }
        state = .idle
        awaitingFollowUp = allowsFollowUp()
        onTranscript?(t)
    }

    private func failed(_ message: String, _ gen: Int) {
        guard gen == generation, state.isBusy else { return }
        limitTimer?.cancel(); limitTimer = nil
        generation += 1
        engine.cancel()
        // If the user already pressed the mic to send and we have text, a late recognizer error shouldn't lose it.
        if case .finishing(let p) = state, !p.trimmingCharacters(in: .whitespaces).isEmpty, canSend() {
            state = .idle; onTranscript?(p.trimmingCharacters(in: .whitespaces)); return
        }
        state = .failed(message)
    }
}
