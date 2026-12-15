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

/// Push-to-talk voice input: press the mic to start, press again to send what was heard.
/// Esc, Stop, Pause or losing the brain cancels listening without sending anything.
@MainActor @Observable
public final class VoiceInput {
    public private(set) var state: VoiceState = .idle
    public private(set) var onDevice = false
    @ObservationIgnored public var onTranscript: ((String) -> Void)?
    /// Whether an instruction could be sent right now (the app passes model.canType).
    @ObservationIgnored public var canSend: () -> Bool = { true }
    @ObservationIgnored public var maxListen: TimeInterval = 60
    @ObservationIgnored private let engine: SpeechEngine
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var limitTimer: Task<Void, Never>?

    public init(engine: SpeechEngine) { self.engine = engine }

    /// The mic button.
    public func toggle() {
        switch state {
        case .idle, .failed: start()
        case .listening(let p): finish(p)
        case .requestingPermission, .finishing: break
        }
    }

    /// Cancel without sending (Esc, Stop, Pause, disconnect, or the user switching to typing).
    public func cancel() {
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
        state = .requestingPermission
        engine.authorize { [weak self] problem in
            Task { @MainActor in self?.authorized(problem, gen) }
        }
    }

    private func authorized(_ problem: String?, _ gen: Int) {
        guard gen == generation, state == .requestingPermission else { return }
        if let problem { state = .failed(problem); return }
        do {
            try engine.start(
                onPartial: { [weak self] t in Task { @MainActor in self?.partial(t, gen) } },
                onFinal: { [weak self] t in Task { @MainActor in self?.final(t, gen) } },
                onError: { [weak self] e in Task { @MainActor in self?.failed(e, gen) } })
        } catch {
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
        state = .finishing(partial: partial)
        engine.finish()
    }

    private func partial(_ text: String, _ gen: Int) {
        guard gen == generation else { return }
        switch state {
        case .listening: state = .listening(partial: text)
        case .finishing: state = .finishing(partial: text)
        default: break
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
