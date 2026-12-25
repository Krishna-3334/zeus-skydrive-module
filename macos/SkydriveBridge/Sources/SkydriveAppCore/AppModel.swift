import Foundation
import Observation
import SkydriveProtocol
import SkydriveSafety
import SkydriveBrainClient
import SkydriveAccessibility
import SkydriveCapture
import SkydriveExecutor
import CoreGraphics
import Security

public struct TranscriptItem: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case user, assistant, notice, error, proposal }
    public let id: String
    public var kind: Kind
    public var text: String
    public var footnote: String?
    public var done: Bool
    init(_ kind: Kind, _ text: String, id: String = Envelope.newID(), footnote: String? = nil, done: Bool = true) {
        self.id = id; self.kind = kind; self.text = text; self.footnote = footnote; self.done = done
    }
}

public enum Prefs {
    public static let planner = "plannerMode"
    public static let startBrainAtLaunch = "startBrainAtLaunch"
    public static let showBarAtLaunch = "showBarAtLaunch"
    public static let barPosition = "barPosition"
    public static let executionEnabled = "executionEnabled"
    public static let observationEnabled = "observationEnabled"
    public static let handsFree = "handsFreeVoice"
    public static let speechPause = "speechPause"
    public static let speakReplies = "speakReplies"
    public static let geminiModel = "geminiModel"
    public static let showDockIcon = "showDockIcon"
    public static let overlayColor = "overlayColor"
    public static let actionSpeed = "actionSpeed"
    public static let modelSpeed = "modelSpeed"
    public static let customInstructions = "customInstructions"
    public static let instantCommands = "instantCommands"
    public static let safetyMode = "safetyMode"
    public static func registerDefaults(_ d: UserDefaults = .standard) {
        d.register(defaults: [planner: PlannerMode.local.rawValue, startBrainAtLaunch: true, showBarAtLaunch: true, barPosition: "center",
                                executionEnabled: true, observationEnabled: true, speakReplies: false, AIProviderSettings.defaultProviderKey: "gemini",
                                showDockIcon: false, overlayColor: OverlayAccentColor.blue.rawValue, actionSpeed: ActionSpeed.balanced.rawValue,
                                modelSpeed: "default", customInstructions: "", instantCommands: true,
                                safetyMode: SafetyMode.routineAutonomous.rawValue])
        migrate(d)
    }
    /// Stage 5 stored planner "gemini" and "geminiModel"; Stage 7 uses planner "ai" + per-provider settings.
    static func migrate(_ d: UserDefaults) {
        if d.string(forKey: planner) == "gemini" {
            d.set(PlannerMode.ai.rawValue, forKey: planner)
            d.set("gemini", forKey: AIProviderSettings.defaultProviderKey)
        }
        if let m = d.string(forKey: geminiModel), d.string(forKey: "aiModel.gemini") == nil { d.set(m, forKey: "aiModel.gemini") }
    }
}

/// App-level state and the only place UI commands meet the brain. Main-actor only.
///
/// Safety rules enforced here (on top of BrainClient/SafetyController):
/// - The phase is derived from facts (`AppFacts.phase`); the UI cannot set it.
/// - Emergency stop goes to the local SafetyController first and works with no brain, no client, no connection.
/// - A halt is cleared only by an explicit new session (`startSession`). No event clears it.
/// - Input goes through the local gate and execution preference before the executor.
@MainActor @Observable
public final class AppModel {
    public private(set) var facts = AppFacts()
    public var phase: AppPhase { facts.phase }
    public private(set) var transcript: [TranscriptItem] = []
    /// Brain-reported progress for the running instruction ("planning", ...). nil when idle.
    public private(set) var activity: String?
    public private(set) var firstActionMs: Int?
    @ObservationIgnored private var requestStart: TimeInterval?
    public private(set) var brainInfo: BrainSupervisor.Running?

    /// A proposal waiting for the user's Allow / Don't allow. Times out (= not allowed).
    public private(set) var pendingConfirmation: PendingConfirmation?
    /// "Watching your screen", a permission hint, or a capture error. nil when not capturing.
    public private(set) var captureStatus: String?
    /// Enabled by default for routine autonomy in live(). When off, proposals are shown and reported as skipped.
    public var executionEnabled = false
    /// Screen frames are captured only while a session is active and this is on.
    public var observationEnabled = true
    /// Full autonomy for routine tasks (default) vs strict AX verification.
    public var safetyMode: SafetyMode = .routineAutonomous
    /// Usage meter for the current app session (tokens & requests).
    public private(set) var usage = UsageTotals()
    /// Number of persistent drawings currently on the overlay.
    public var activeAnnotationCount = 0

    /// The one SafetyController for the app's lifetime; every BrainClient shares it.
    public let safety = SafetyController()

    @ObservationIgnored public var onRequestEnded: ((Bool) -> Void)?
    @ObservationIgnored public var onFactsChange: ((AppFacts) -> Void)?
    /// Overlay feedback (pointer, highlight, circle, arrow, explain, clear).
    @ObservationIgnored public var onCue: ((OverlayCue) -> Void)?
    /// Skydrive is about to act for the user: its own bar must let go of the keyboard.
    @ObservationIgnored public var onYieldKeyboard: (() -> Void)?
    /// Moves the control bar off a point Skydrive is about to click.
    @ObservationIgnored public let barClearance: BarClearance
    /// A finished assistant reply (for spoken replies).
    @ObservationIgnored public var onReplyFinished: ((String) -> Void)?
    @ObservationIgnored public let frames: FrameMappingStore
    @ObservationIgnored public var confirmationTimeout: TimeInterval = 10
    @ObservationIgnored public private(set) var framesSent = 0
    @ObservationIgnored private let frameSource: FrameSource?
    @ObservationIgnored private let executor: ComputerExecutor?
    @ObservationIgnored private let elementsCollector: (@Sendable () -> (appName: String, elements: [AXCollectedElement]))?
    @ObservationIgnored private var capturing = false
    @ObservationIgnored private var collectingElements = false
    @ObservationIgnored private var askedScreenPermission = false
    @ObservationIgnored private var confirmTimer: Task<Void, Never>?
    @ObservationIgnored private var pendingAction: (ActionProposal, ExecAction, CGPoint?)?
    /// The element the user was asked about. Read again after Allow: a different one is never acted on.
    @ObservationIgnored private var pendingTarget: InspectedElement?
    @ObservationIgnored private var withdrawnActions = Set<String>()
    @ObservationIgnored private let secretStore: SecretStore
    @ObservationIgnored private let makeLauncher: @MainActor () throws -> BrainLauncher
    @ObservationIgnored private let makeClient: @MainActor (URL, String, SafetyController) -> BrainClient
    @ObservationIgnored private let targetResolver: (@Sendable (ActionProposal) -> InspectedElement?)?
    @ObservationIgnored private var launcher: BrainLauncher?
    @ObservationIgnored private var client: BrainClient?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pendingStart = false
    @ObservationIgnored private var pendingInstruction: String?
    @ObservationIgnored private var currentAssistantID: String?
    @ObservationIgnored private var killSwitch = KillSwitch()
    @ObservationIgnored private var crashTimes: [Date] = []
    public static let maxRestartsPerMinute = 3

    public init(secretStore: SecretStore,
                makeLauncher: @escaping @MainActor () throws -> BrainLauncher,
                makeClient: @escaping @MainActor (URL, String, SafetyController) -> BrainClient = { BrainClient(url: $0, secret: $1, safety: $2, clientName: "skydrive-macos") },
                targetResolver: (@Sendable (ActionProposal) -> InspectedElement?)? = nil,
                frames: FrameMappingStore = FrameMappingStore(),
                frameSource: FrameSource? = nil,
                executor: ComputerExecutor? = nil,
                barClearance: BarClearance = BarClearance(),
                elementsCollector: (@Sendable () -> (appName: String, elements: [AXCollectedElement]))? = nil) {
        self.secretStore = secretStore; self.makeLauncher = makeLauncher; self.makeClient = makeClient; self.targetResolver = targetResolver
        self.frames = frames; self.frameSource = frameSource; self.executor = executor; self.barClearance = barClearance; self.elementsCollector = elementsCollector
    }

    /// Production wiring: Keychain secret, supervisor for the repo's brain, read-only Accessibility lookups.
    public static func live() -> AppModel {
        Prefs.registerDefaults()
        let inspector = AXTargetInspector()
        let frames = FrameMappingStore()
        let clearance = BarClearance()
        let m = AppModel(secretStore: brainSecretStore(infoDictionary: Bundle.main.infoDictionary), makeLauncher: {
            let settings = try BrainLaunchSettings.resolve()
            let mode = PlannerMode(rawValue: UserDefaults.standard.string(forKey: Prefs.planner) ?? "") ?? .none
            return try settings.supervisor(planner: mode)
        }, targetResolver: liveTargetResolver(inspector: inspector, frames: frames, clearance: clearance), frames: frames, frameSource: ScreenFrameSource(), executor: ComputerExecutor(),
           barClearance: clearance,
           elementsCollector: { AXElementCollector.collectFrontmost() })
        m.executionEnabled = UserDefaults.standard.bool(forKey: Prefs.executionEnabled)
        m.observationEnabled = UserDefaults.standard.bool(forKey: Prefs.observationEnabled)
        m.safetyMode = SafetyMode(rawValue: UserDefaults.standard.string(forKey: Prefs.safetyMode) ?? "") ?? .routineAutonomous
        return m
    }

    /// Reads the real target of an action through Accessibility. Used by the app and by skydrive-probe.
    public nonisolated static func liveTargetResolver(inspector: any TargetInspector = AXTargetInspector(), frames: FrameMappingStore,
                                                      clearance: BarClearance? = nil) -> @Sendable (ActionProposal) -> InspectedElement? {
        { p in
            // Swift's OWN reading of the target, at the point the action would really land (frame pixels mapped
            // with that frame's geometry). Read-only; nil without the Accessibility permission (never prompts),
            // and nil makes the gate require confirmation.
            switch p.type {
            case "click", "double_click", "right_click", "move_pointer", "scroll":
                guard let x = p.params["x"]?.double, let y = p.params["y"]?.double, let map = frames.mapping(for: p.frameID, maxAge: AppModel.maxFrameAge) else { return nil }
                let g = map.toGlobal(x, y)
                if clearance?.clear([g]) == true { usleep(50_000) } // let the window server catch up
                return inspector.element(atScreenPoint: g.x, g.y)
            case "drag":
                guard let x = p.params["x"]?.double, let y = p.params["y"]?.double, let map = frames.mapping(for: p.frameID, maxAge: AppModel.maxFrameAge) else { return nil }
                let g = map.toGlobal(x, y)
                var ends = [g]
                if let fx = p.params["from_x"]?.double, let fy = p.params["from_y"]?.double { ends.append(map.toGlobal(fx, fy)) }
                if clearance?.clear(ends) == true { usleep(50_000) }
                return inspector.element(atScreenPoint: g.x, g.y)
            case "type_text", "key_press":
                // Right after an instruction is sent, focus is still moving from the control bar back to the user's app.
                // Wait briefly for it (never on the main thread); if it stays here, the gate refuses.
                let ownPID = ProcessInfo.processInfo.processIdentifier
                func keyboardTarget() -> InspectedElement? {
                    let target = inspector.focusedElement()
                    if ControlBarPanel.holdsKeyboard {
                        return InspectedElement(role: "AXOwnWindow", pid: ownPID)
                    }
                    return target
                }
                var el = keyboardTarget()
                for _ in 0..<10 where !Thread.isMainThread && el?.pid == ownPID {
                    usleep(50_000)
                    el = keyboardTarget()
                }
                return el
            default: return nil
            }
        }
    }

    // MARK: - Derived UI helpers

    public var isScriptedPlanner: Bool { brainInfo?.planner == PlannerMode.scripted.rawValue }
    /// Simple commands on this Mac: no AI, nothing leaves the Mac.
    public var isLocalPlanner: Bool { brainInfo?.planner == PlannerMode.local.rawValue }
    /// The brain runs a real AI provider (e.g. "vision:gemini:<model>").
    public var isRealAI: Bool { brainInfo?.planner?.hasPrefix("vision:") == true }
    /// AI settings (planner, provider, model, key) changed since the brain started: they apply on the next brain start.
    /// The app never restarts the brain by itself; Settings shows a Restart Brain button.
    public private(set) var brainConfigStale = false
    public func aiSettingsChanged() { if facts.brain != .notStarted { brainConfigStale = true } }
    /// Restarting now would end a session the user has open (Settings asks first).
    public var restartInterruptsSession: Bool { facts.hasSession && facts.local != .halted && facts.brainSessionState != "stopped" }
    /// The provider gets a continuous stream of frames while a request runs, not one picture per step.
    public var streamsScreen: Bool { realAIProvider.map { $0.model == "gemini-3.8-live" } ?? false }
    /// The provider and model the running brain really uses ("vision:<provider>:<model>"), for disclosures.
    public var realAIProvider: (label: String, model: String)? {
        guard let p = brainInfo?.planner, p.hasPrefix("vision:") else { return nil }
        let parts = p.dropFirst("vision:".count).split(separator: ":", maxSplits: 1).map(String.init)
        guard let id = parts.first else { return nil }
        let model = parts.count > 1 ? parts[1] : ""
        let suffix = " + ChatGPT fallback"
        if id == "anthropic", model.hasSuffix(suffix) {
            return ("Claude + ChatGPT fallback", String(model.dropLast(suffix.count)))
        }
        return (AIProviderInfo.info(id)?.label ?? id, model)
    }
    /// One short line for the status pill. Always says what is happening now; approval comes first.
    public var statusLine: String {
        if pendingConfirmation != nil { return "Needs your OK" }
        switch phase {
        case .active:
            guard let item = transcript.last(where: { $0.kind == .assistant }), !item.done else { return "Ready for your request" }
            if activity == "verifying" { return "Checking the result…" }
            if let line = item.text.split(separator: "\n").last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) { return String(line) }
            switch activity {
            case "observing": return "Looking at the screen…"
            case "acting": return "Working…"
            default: return "Thinking…"
            }
        case .stopped(let why): return why.hasPrefix("Stopped") ? why : "Stopped: \(why)"
        default: return phase.title
        }
    }
    /// A finished reply too long for the status pill, or an error, that the user should see without opening details.
    public var hasSomethingToRead: Bool {
        guard let item = transcript.last(where: { $0.kind != .proposal }) else { return false }
        switch item.kind {
        case .error: return true
        case .assistant: return item.done && (!item.text.isEmpty || item.footnote != nil)
        default: return false
        }
    }
    public var linkUp: Bool { facts.link == .up }
    public var canStartSession: Bool {
        guard linkUp else { return false }
        switch phase { case .ready, .stopped: return true; default: return false }
    }
    public var canType: Bool { switch phase { case .ready, .active, .stopped: return linkUp; default: return false } }
    public var canPause: Bool { phase == .active }
    public var canResume: Bool { phase == .paused && linkUp }
    public var canStop: Bool { facts.hasSession && facts.local != .halted && facts.brainSessionState != "stopped" }

    // MARK: - Brain lifecycle

    /// Start (or adopt) the brain and connect. Also used for Retry and Restart.
    public func startBrain() {
        brainConfigStale = false
        teardownClient()
        let old = launcher
        let newLauncher: BrainLauncher
        do { newLauncher = try makeLauncher() } catch {
            launcher = nil; old?.stop()
            facts.brain = .failed(Self.describe(error)); facts.link = .down; return sync()
        }
        launcher = newLauncher
        newLauncher.onCrash = { [weak self] code in Task { @MainActor in self?.brainCrashed(code, newLauncher) } }
        generation += 1
        let gen = generation, store = secretStore
        facts.brain = .starting; facts.link = .down; brainInfo = nil
        sync()
        Task.detached {
            old?.stop()
            do {
                let secret = try store.loadOrCreate()
                let running = try newLauncher.ensureRunning(secret: secret)
                await self.brainStarted(running, secret: secret, gen: gen)
            } catch {
                let msg = Self.describe(error)
                await self.brainFailed(msg, gen: gen)
            }
        }
    }

    private func brainStarted(_ r: BrainSupervisor.Running, secret: String, gen: Int) {
        guard gen == generation else { return }
        facts.brain = .running; brainInfo = r
        let c = makeClient(URL(string: "ws://127.0.0.1:\(r.port)/v1/brain")!, secret, safety)
        c.targetResolver = targetResolver
        c.setSafetyMode(safetyMode)
        if elementsCollector != nil { c.setAXTrusted(AXTargetInspector.isTrusted) }
        client = c
        eventsTask = Task { [weak self] in for await e in c.events { self?.handle(e, from: c) } }
        facts.link = .connecting
        c.connect()
        sync()
    }

    private func brainFailed(_ message: String, gen: Int) {
        guard gen == generation else { return }
        facts.brain = .failed(message); facts.link = .down
        sync()
    }

    /// The supervisor saw our spawned brain die. Restart it a bounded number of times; the client reconnects
    /// to the same port by itself and the session (gone with the old brain) is reported as lost.
    private func brainCrashed(_ status: Int32, _ which: BrainLauncher) {
        guard which === launcher else { return }
        let now = Date()
        crashTimes = crashTimes.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard crashTimes.count <= Self.maxRestartsPerMinute else {
            facts.brain = .failed("The brain stopped unexpectedly \(crashTimes.count) times in a minute. Use Restart Brain to try again.")
            client?.cancelReconnection()
            return sync()
        }
        note("The brain stopped unexpectedly (status \(status)). Restarting it…", kind: .error)
        let gen = generation, store = secretStore
        Task.detached {
            do {
                let r = try which.ensureRunning(secret: try store.loadOrCreate())
                await self.brainRestarted(r, gen: gen)
            } catch {
                let msg = Self.describe(error)
                await self.brainFailed(msg, gen: gen)
            }
        }
        sync()
    }

    private func brainRestarted(_ r: BrainSupervisor.Running, gen: Int) {
        guard gen == generation else { return }
        brainInfo = r; facts.brain = .running
        sync()
    }

    /// Clean shutdown: tell nothing new to run, close the socket, stop a brain we started (adopted ones are left alone).
    public func shutdown() {
        generation += 1
        pendingStart = false; pendingInstruction = nil
        teardownClient()
        launcher?.stop(); launcher = nil
        facts.brain = .notStarted; facts.link = .down; facts.hasSession = false; facts.brainSessionState = nil; brainInfo = nil
        sync()
    }

    private func teardownClient() {
        stopCapture()
        eventsTask?.cancel(); eventsTask = nil
        client?.shutdown(); client = nil
        facts.hasSession = false; facts.brainSessionState = nil
        if facts.local != .halted { safety.sessionEnded() }
    }

    // MARK: - Session commands

    public func startSession() {
        guard let c = client, canStartSession else { return }
        if facts.hasSession, facts.brainSessionState == "idle", facts.local != .halted {
            c.startSession()
        } else {
            facts.endReason = nil
            pendingStart = true
            c.createSession() // explicit user action: the only thing that clears a previous halt
            note("New session started", kind: .notice)
        }
        sync()
    }

    /// Returns true if the text was accepted (the caller clears its input field).
    @discardableResult
    public func send(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 16_000 else { return false }
        guard canType else { return false }
        requestStart = ProcessInfo.processInfo.systemUptime
        firstActionMs = nil
        switch phase {
        case .active: sendNow(text)
        case .ready, .stopped:
            guard canStartSession else { return false }
            pendingInstruction = text
            startSession()
        default: return false
        }
        return true
    }

    private func sendNow(_ text: String) {
        guard let c = client else { return }
        if elementsCollector != nil { c.setAXTrusted(AXTargetInspector.isTrusted) }
        onYieldKeyboard?()
        let id = c.sendInstruction(text)
        transcript.append(TranscriptItem(.user, text))
        transcript.append(TranscriptItem(.assistant, "", id: id, done: false))
        currentAssistantID = id
        trimTranscript()
    }

    public func pause() { client?.pause(); sync() }

    public func resume() {
        guard let c = client, canResume else { return }
        if !c.resume() { note("Couldn't continue: the brain isn't attached yet.", kind: .error) }
        sync()
    }

    /// The Stop button: ends the session immediately, locally first.
    public func stop() { emergencyStop(reason: "Stopped by you") }

    /// Always available. Local and synchronous; the brain is told when reachable.
    public func emergencyStop(reason: String = "Emergency stop") {
        if let c = client { c.emergencyStop(reason: reason) } else { safety.emergencyStop(reason) }
        pendingStart = false; pendingInstruction = nil; activity = nil
        finishAssistant(footnote: "Stopped")
        sync()
    }

    /// Esc pressed (global hotkey or local key monitor). Twice within 1 s = emergency stop.
    public func escapePressed(at t: Double = ProcessInfo.processInfo.systemUptime) {
        if killSwitch.escapePressed(at: t) { emergencyStop(reason: "Esc pressed twice") }
    }

    public func clearTranscript() { transcript.removeAll(); firstActionMs = nil; requestStart = nil }
    public func resetUsage() { usage = UsageTotals() }
    public func clearOverlayAnnotations() {
        activeAnnotationCount = 0
        onCue?(OverlayCue(kind: .annotation, shape: .clear, point: nil, label: ""))
    }
    public func syncSessionConfig() {
        let d = UserDefaults.standard
        let speed = ActionSpeed(rawValue: d.string(forKey: Prefs.actionSpeed) ?? "") ?? .balanced
        client?.sendSessionConfig(
            customInstructions: d.string(forKey: Prefs.customInstructions) ?? "",
            modelSpeed: d.string(forKey: Prefs.modelSpeed) ?? "default",
            instantCommands: d.object(forKey: Prefs.instantCommands) == nil ? true : d.bool(forKey: Prefs.instantCommands),
            stepDelayMs: Int((speed.stepDelaySeconds * 1000).rounded())
        )
    }

    // MARK: - Brain events

    private func handle(_ e: BrainEvent, from c: BrainClient) {
        guard c === client else { return }
        switch e {
        case .connected:
            facts.link = .up
        case .message(let m):
            handleMessage(m, c)
        case .proposal(let p, let decision):
            handleProposal(p, decision, c)
        case .disconnected:
            if case .unavailable = facts.link {} else { facts.link = .down }
        case .reconnecting(let n, _):
            facts.link = .reconnecting(n)
        case .reattached(let st):
            facts.brainSessionState = st
            if facts.local != .halted { note("Reconnected. The session is paused: press Continue to go on.", kind: .notice) }
        case .sessionLost(let why):
            facts.hasSession = false; facts.brainSessionState = nil
            if facts.local != .halted { safety.sessionEnded(); facts.endReason = "Session ended: \(why)" }
            pendingInstruction = nil; activity = nil
            finishAssistant(footnote: "Session lost")
        case .permanentlyUnavailable(let why):
            var msg = why
            if brainInfo?.origin == .adopted, why.contains("auth") {
                msg = "A brain started outside the app is running with different credentials. Quit it, then choose Retry."
            }
            facts.link = .unavailable(msg)
        case .brainError(let code, let message):
            // duplicate_action_result: our "denied" crossed with the brain's own cancellation on stop or pause. Harmless.
            if code != "unknown_session" && code != "duplicate_action_result" { note("\(message) (\(code))", kind: .error) }
        }
        sync()
    }

    private func handleMessage(_ m: Envelope, _ c: BrainClient) {
        switch m.type {
        case "session.created":
            facts.hasSession = true; facts.brainSessionState = "idle"; facts.endReason = nil
            if pendingStart { pendingStart = false; c.startSession() }
        case "session.state":
            let st = m.data["state"]?.string ?? "unknown"
            facts.brainSessionState = st
            switch st {
            case "active":
                syncSessionConfig()
                if let t = pendingInstruction, safety.state == .active { pendingInstruction = nil; sendNow(t) }
            case "paused":
                // "user" / "user_takeover" are echoes of a pause THIS app requested, and it already paused locally
                // when it sent it. Re-applying the echo would undo a Continue pressed in between (the
                // pause -> continue race), leaving the bar stuck on Paused. Any other pause (brain-initiated)
                // still pauses locally: never keep acting while the brain says paused.
                let reason = m.data["reason"]?.string
                if reason != "user" && reason != "user_takeover" { safety.pause() }
                activity = nil
            case "stopped", "expired":
                if facts.local != .halted { safety.sessionEnded() }
                if facts.endReason == nil { facts.endReason = m.data["reason"]?.string.map { "Session ended: \($0)" } ?? "Session ended" }
                activity = nil
            default: break
            }
        case "ai.status":
            activity = m.data["phase"]?.string
        case "ai.usage":
            let instant = m.data["instant"]?.bool ?? false
            if instant {
                usage.instantCommands += 1
            } else {
                usage.requests += 1
                usage.promptTokens += m.data["prompt_tokens"]?.int ?? 0
                usage.completionTokens += m.data["completion_tokens"]?.int ?? 0
                usage.totalTokens += m.data["total_tokens"]?.int ?? 0
            }
        case "ai.text.delta":
            if let d = m.data["delta"]?.string, let id = m.data["instruction_id"]?.string ?? currentAssistantID,
               let i = transcript.lastIndex(where: { $0.id == id }) {
                transcript[i].text += d
            }
        case "instruction.completed":
            if let id = m.data["instruction_id"]?.string, id != currentAssistantID {
                closeAssistant(id, footnote: m.data["summary"]?.string)
                break
            }
            guard currentAssistantID != nil else { break }
            activity = nil
            if let id = currentAssistantID, let item = transcript.last(where: { $0.id == id }), !item.text.isEmpty { onReplyFinished?(item.text) }
            let summary = m.data["summary"]?.string
            finishAssistant(footnote: summary)
            onRequestEnded?(!(summary?.lowercased().hasPrefix("stopped") ?? false))
        case "instruction.failed":
            if let id = m.data["instruction_id"]?.string, id != currentAssistantID {
                closeAssistant(id, footnote: "Failed")
                break
            }
            onRequestEnded?(false)
            activity = nil
            finishAssistant(footnote: nil)
            let code = m.data["code"]?.string ?? ""
            if code == "planner_not_configured" {
                note("No AI provider is connected yet. Choose “Simple commands on this Mac” or an AI provider in Settings › AI, then restart the brain.", kind: .error)
            } else {
                note(m.data["message"]?.string ?? "The instruction failed (\(code)).", kind: .error)
            }
        case "action.cancelled":
            // Withdrawn by the brain (its model changed its mind, or a newer request took over): Allow must not run it.
            let ids = (m.data["action_ids"]?.array ?? []).compactMap(\.string)
            withdrawnActions.formUnion(ids)
            if let pc = pendingConfirmation, ids.contains(pc.actionID) {
                confirmTimer?.cancel(); confirmTimer = nil
                pendingConfirmation = nil; pendingAction = nil; pendingTarget = nil
                setProposalFootnote(pc.actionID, "Not done: no longer needed")
            }
        case "instruction.cancelled":
            // A new request interrupts the running one: only the OLD reply ends. The new one is still in progress.
            if let id = m.data["instruction_id"]?.string, id != currentAssistantID {
                closeAssistant(id, footnote: "Cancelled: \(m.data["reason"]?.string ?? "")")
                break
            }
            activity = nil
            onRequestEnded?(false)
            finishAssistant(footnote: "Cancelled: \(m.data["reason"]?.string ?? "")")
        case "brain.shutdown":
            note("The brain is shutting down.", kind: .notice)
        default:
            break
        }
    }

    // MARK: - Helpers

    private func sync() {
        facts.local = safety.state
        facts.haltReason = safety.haltReason
        if pendingConfirmation != nil, safety.state != .active || !linkUp {
            resolveConfirmation(approved: false, reason: "the session was paused or stopped", decision: "rejected")
        }
        updateCapture()
        onFactsChange?(facts)
    }

    private func note(_ text: String, kind: TranscriptItem.Kind) {
        transcript.append(TranscriptItem(kind, text)); trimTranscript()
    }

    private func finishAssistant(footnote: String?) {
        guard let id = currentAssistantID else { return }
        closeAssistant(id, footnote: footnote)
        currentAssistantID = nil
    }

    private func closeAssistant(_ id: String, footnote: String?) {
        guard let i = transcript.lastIndex(where: { $0.id == id }), !transcript[i].done else { return }
        transcript[i].done = true
        if let f = footnote, !f.isEmpty { transcript[i].footnote = f }
        if transcript[i].text.isEmpty, footnote == nil { transcript.remove(at: i) }
    }

    private func trimTranscript() { if transcript.count > 200 { transcript.removeFirst(transcript.count - 200) } }

    nonisolated static func describe(_ error: Error) -> String {
        switch error {
        case let e as SecretStoreError:
            switch e {
            case .keychain(let s) where s == errSecUserCanceled || s == errSecAuthFailed || s == errSecInteractionNotAllowed:
                return "Keychain access to the brain key was declined (status \(s)). Choose Restart Brain and pick Always Allow. "
                    + "If this keeps happening after rebuilds, delete the \"com.zeus.skydrive.brain\" item in Keychain Access; a new one is created."
            case .keychain(let s): return "Couldn't read or create the brain secret in your Keychain (status \(s))."
            case .random: return "Couldn't generate a secure random secret."
            case .malformed: return "The brain secret stored in your Keychain is malformed."
            }
        case let e as CustomStringConvertible: return e.description
        default: return error.localizedDescription
        }
    }

    static func describe(_ p: ActionProposal) -> String {
        if p.type == "open_app", let app = p.params["app"]?.string { return "Open \(app)" }
        if p.type == "close_app", let app = p.params["app"]?.string { return "Close \(app)" }
        if p.type == "open_url", let url = p.params["url"]?.string {
            if let app = p.params["app"]?.string, !app.isEmpty { return "Open \(url) in \(app)" }
            return "Open \(url)"
        }
        if p.type == "clear_annotations" { return "Clear overlay drawings" }
        let x = p.params["x"]?.double.map { String(Int($0)) }, y = p.params["y"]?.double.map { String(Int($0)) }
        var s = "Proposed \(p.type.replacingOccurrences(of: "_", with: " "))"
        if let x, let y { s += " at (\(x), \(y))" }
        if let hint = p.params["target_label"]?.string { s += " on “\(hint)” (brain's label, unverified)" }
        else if let lbl = p.params["label"]?.string, !lbl.isEmpty { s += " “\(lbl)”" }
        return s
    }

    static func describe(_ d: GateDecision) -> String {
        switch d {
        case .allow: "Safety gate: allowed"
        case .reject(let r): "Safety gate: refused (\(r))"
        case .needsConfirmation(let rs): "Safety gate: needs your confirmation (\(rs.joined(separator: "; ")))"
        }
    }
}

// MARK: - Screen observation, action execution, confirmation, takeover (Stage 5)

extension AppModel {
    static let observeOnly: Set<String> = ["wait", "request_screenshot", "explain", "highlight", "draw_circle", "draw_arrow", "clear_annotations"]
    /// A proposal aimed using a frame older than this is refused: the screen may have moved on.
    nonisolated static let maxFrameAge: TimeInterval = 45

    // MARK: Capture

    nonisolated static func captureEdge(planner: String?) -> Int { planner?.hasPrefix("vision:ollama:") == true ? 768 : 1280 }

    /// Frames flow only while: observation is on, the link is up, and the session is active on BOTH sides.
    /// Paused, stopped, halted, reconnecting: capture stops (nothing is captured or kept).
    private func updateCapture() {
        guard let src = frameSource else { return }
        let want = observationEnabled && linkUp && facts.hasSession && safety.state == .active && facts.brainSessionState == "active"
        if want, !capturing {
            guard src.hasPermission else {
                if !askedScreenPermission { askedScreenPermission = true; src.requestPermission() }
                let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Zeus Skydrive"
                captureStatus = "Screen access needed: enable \(appName) in System Settings › Privacy & Security › Screen & System Audio Recording. If missing, click + and select \(Bundle.main.bundleURL.path). Quit and reopen \(appName)."

                return
            }
            // A model on this Mac spends seconds per picture, mostly by size; a smaller one roughly halves that.
            (src as? ScreenFrameSource)?.options.maxEdge = Self.captureEdge(planner: brainInfo?.planner)
            capturing = true
            captureStatus = "Watching your screen"
            frames.clear()
            Task { [weak self] in
                do {
                    try await src.start(onFrame: { f in Task { @MainActor in self?.deliver(f) } },
                                        onError: { msg in Task { @MainActor in self?.captureFailed(msg) } })
                } catch {
                    let msg = error.localizedDescription
                    await self?.captureFailed("Screen capture couldn't start: \(msg)")
                }
            }
        } else if !want, capturing {
            stopCapture()
        }
    }

    private func stopCapture() {
        guard capturing else { return }
        capturing = false
        frameSource?.stop()
        frames.clear() // geometry of frames from a paused/stopped session must never place a later click
        captureStatus = nil
    }

    private func captureFailed(_ message: String) {
        capturing = false
        frameSource?.stop()
        captureStatus = message
    }

    /// One frame to the brain over the existing binary WebSocket transport. At most one in flight.
    private func deliver(_ f: CapturedFrame) {
        guard capturing, let c = client, let src = frameSource else { frameSource?.frameDelivered(); return }
        let id = Envelope.newID()
        frames.record(id, f.mapping)
        framesSent += 1
        c.sendFrame(jpeg: f.jpeg, frameID: id, seq: f.seq, capturedAtMs: f.capturedAtMs, width: f.width, height: f.height, changedRect: f.changedRect) { _ in
            src.frameDelivered()
        }
        // One Accessibility walk at a time: a slow app must not pile up work behind it.
        if let collector = elementsCollector, !collectingElements {
            collectingElements = true
            let mapping = f.mapping
            Task.detached(priority: .utility) { [weak c, weak self] in
                let (appName, raw) = collector()
                await self?.elementsCollected()
                guard !appName.isEmpty else { return }
                var mapped: [[String: JSONValue]] = []
                for el in raw {
                    guard let topLeft = mapping.toShot(el.globalFrame.minX, el.globalFrame.minY) else { continue }
                    let bottomRight = mapping.toShot(el.globalFrame.maxX, el.globalFrame.maxY) ?? topLeft
                    let w = Double(max(1, bottomRight.x - topLeft.x))
                    let h = Double(max(1, bottomRight.y - topLeft.y))
                    let cx = Double(topLeft.x) + w / 2
                    let cy = Double(topLeft.y) + h / 2
                    mapped.append([
                        "id": .number(Double(el.id)),
                        "role": .string(el.role),
                        "label": .string(el.label),
                        "x": .number(cx),
                        "y": .number(cy),
                        "w": .number(w),
                        "h": .number(h),
                    ])
                }
                // Also when nothing was readable: which app is in front is known either way, and the brain needs it.
                c?.sendElements(frameID: id, appName: appName, elements: mapped)
            }
        }
    }

    private func elementsCollected() { collectingElements = false }

    // MARK: Proposals

    /// Global (Quartz) point for a proposal's frame-pixel coordinates, using the geometry of the frame it names.
    func globalPoint(for p: ActionProposal) -> CGPoint? {
        guard let x = p.params["x"]?.double, let y = p.params["y"]?.double, x.isFinite, y.isFinite else { return nil }
        if let m = frames.mapping(for: p.frameID, maxAge: Self.maxFrameAge) {
            return m.toGlobal(x, y)
        }
        // Instant scroll when no frame exists yet (and no specific frame was named): use display center.
        if p.type == "scroll", p.frameID == nil {
            return CGPoint(x: x, y: y)
        }
        return nil
    }

    func globalOriginPoint(for p: ActionProposal) -> CGPoint? {
        guard let fx = p.params["from_x"]?.double, let fy = p.params["from_y"]?.double, fx.isFinite, fy.isFinite,
              let m = frames.mapping(for: p.frameID, maxAge: Self.maxFrameAge) else { return nil }
        return m.toGlobal(fx, fy)
    }

    static func execAction(for p: ActionProposal, at point: CGPoint?, from origin: CGPoint? = nil) -> ExecAction? {
        switch p.type {
        case "click": return point.map { .click($0) }
        case "double_click": return point.map { .doubleClick($0) }
        case "right_click": return point.map { .rightClick($0) }
        case "drag":
            guard let from = origin, let to = point else { return nil }
            return .drag(from: from, to: to)
        case "move_pointer": return point.map { .movePointer($0) }
        case "scroll":
            guard let pt = point else { return nil }
            let dx = Int32(clamping: Int(p.params["dx"]?.double ?? 0)), dy = Int32(clamping: Int(p.params["dy"]?.double ?? 0))
            return .scroll(pt, dx: dx, dy: dy)
        case "type_text": return p.params["text"]?.string.map { .typeText($0) }
        case "key_press": return p.params["keys"]?.array.map { .keyPress($0.compactMap(\.string)) }
        case "open_app": return p.params["app"]?.string.map { .openApp($0) }
        case "close_app": return p.params["app"]?.string.map { .closeApp($0) }
        case "open_url":
            guard let raw = p.params["url"]?.string, let url = URL(string: raw) else { return nil }
            return .openURL(url, app: p.params["app"]?.string)
        default: return nil
        }
    }

    private func setProposalFootnote(_ id: String, _ text: String) {
        if let i = transcript.lastIndex(where: { $0.id == id }) { transcript[i].footnote = text }
    }

    func handleProposal(_ p: ActionProposal, _ decision: GateDecision, _ c: BrainClient) {
        let point = globalPoint(for: p)
        let origin = globalOriginPoint(for: p)
        transcript.append(TranscriptItem(.proposal, Self.describe(p), id: p.actionID, footnote: Self.describe(decision)))
        trimTranscript()
        let label = p.params["text"]?.string ?? p.params["label"]?.string ?? Self.describe(p)

        if case .reject(let why) = decision {
            setProposalFootnote(p.actionID, "Refused by Skydrive's safety check: \(why)")
            onCue?(OverlayCue(kind: .refused, point: point, label: "Refused"))
            c.reportResult(actionID: p.actionID, status: "denied", detail: why)
            return
        }
        if let id = p.instructionID, id != currentAssistantID {
            setProposalFootnote(p.actionID, "Skipped: request replaced")
            c.reportResult(actionID: p.actionID, status: "skipped", detail: "request replaced")
            return
        }
        if Self.observeOnly.contains(p.type) {
            switch p.type {
            case "clear_annotations":
                clearOverlayAnnotations()
                setProposalFootnote(p.actionID, "Cleared drawings")
            case "draw_circle":
                let r = CGFloat(p.params["r"]?.double ?? 36)
                activeAnnotationCount += 1
                onCue?(OverlayCue(kind: .annotation, shape: .circle(radius: r), point: point, label: p.params["label"]?.string ?? "", persistent: true))
                setProposalFootnote(p.actionID, "Drawing circle (no input)")
            case "draw_arrow":
                if let from = origin, let to = point {
                    activeAnnotationCount += 1
                    onCue?(OverlayCue(kind: .annotation, shape: .arrow(from: from), point: to, label: p.params["label"]?.string ?? "", persistent: true))
                }
                setProposalFootnote(p.actionID, "Drawing arrow (no input)")
            case "highlight":
                if let pt = point, let m = frames.mapping(for: p.frameID, maxAge: Self.maxFrameAge) {
                    let wPt = (p.params["w"]?.double ?? 120) * (m.display.widthPt / Double(max(1, m.shotW)))
                    let hPt = (p.params["h"]?.double ?? 48) * (m.display.heightPt / Double(max(1, m.shotH)))
                    let rect = CGRect(x: pt.x - wPt / 2, y: pt.y - hPt / 2, width: wPt, height: hPt)
                    activeAnnotationCount += 1
                    onCue?(OverlayCue(kind: .annotation, shape: .highlight(rect: rect), point: pt, label: p.params["label"]?.string ?? "", persistent: true))
                } else {
                    onCue?(OverlayCue(kind: .proposed, shape: .point, point: point, label: label))
                }
                setProposalFootnote(p.actionID, "Highlighted (no input)")
            case "explain":
                onCue?(OverlayCue(kind: .annotation, shape: .explain, point: point, label: label, persistent: false))
                setProposalFootnote(p.actionID, "Shown only (no input)")
            case "wait":
                let ms = min(10000, max(0, p.params["ms"]?.int ?? 500))
                setProposalFootnote(p.actionID, "Waiting \(ms) ms")
                Task { [weak self, weak c] in
                    try? await Task.sleep(for: .milliseconds(ms))
                    guard let self, let c, self.client === c, self.safety.state == .active,
                          !self.withdrawnActions.contains(p.actionID),
                          p.instructionID == nil || p.instructionID == self.currentAssistantID else { return }
                    let expired = Envelope.nowMs() >= p.expiresAtMs
                    self.setProposalFootnote(p.actionID, expired ? "Wait expired" : "Waited \(ms) ms")
                    c.reportResult(actionID: p.actionID, status: expired ? "expired" : "executed", detail: "wait")
                }
                return
            default:
                setProposalFootnote(p.actionID, "Shown only (no input)")
            }
            c.reportResult(actionID: p.actionID, status: "executed", detail: "shown")
            return
        }
        guard executionEnabled, executor != nil else {
            setProposalFootnote(p.actionID, Self.describe(decision) + " · Not executed: clicking and typing are off (Settings › Safety)")
            onCue?(OverlayCue(kind: .proposed, point: point, label: "Proposed (not executed)"))
            c.reportResult(actionID: p.actionID, status: "skipped", detail: "execution is turned off on this Mac")
            return
        }
        guard let action = Self.execAction(for: p, at: point, from: origin) else {
            setProposalFootnote(p.actionID, "Refused: no screen frame to locate this action")
            c.reportResult(actionID: p.actionID, status: "denied", detail: "no frame mapping for the coordinates")
            return
        }
        if case .needsConfirmation(let reasons) = decision {
            guard pendingConfirmation == nil else {
                setProposalFootnote(p.actionID, "Refused: another action is waiting for your confirmation")
                c.reportResult(actionID: p.actionID, status: "denied", detail: "another confirmation is pending")
                return
            }
            setProposalFootnote(p.actionID, "Waiting for your confirmation: " + reasons.joined(separator: "; "))
            pendingAction = (p, action, point)
            pendingTarget = targetResolver?(p)
            pendingConfirmation = PendingConfirmation(actionID: p.actionID, summary: Self.describe(p), reasons: reasons,
                                                      deadline: Date().addingTimeInterval(confirmationTimeout))
            c.reportConfirmation(actionID: p.actionID, decision: "required")
            onCue?(OverlayCue(kind: .confirming, point: point, label: "Allow? " + Self.describe(p)))
            let timeout = confirmationTimeout
            confirmTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.resolveConfirmation(approved: false, reason: "no answer within \(Int(timeout)) s", decision: "expired")
            }
            return
        }
        run(p, action, point, c)
    }

    /// The user pressed Allow.
    public func confirmPending() { resolveConfirmation(approved: true, reason: "you allowed it", decision: "accepted"); sync() }
    /// The user pressed Don't Allow.
    public func denyPending() { resolveConfirmation(approved: false, reason: "you didn't allow it", decision: "rejected"); sync() }

    func resolveConfirmation(approved: Bool, reason: String, decision: String) {
        guard let pc = pendingConfirmation, let (p, action, point) = pendingAction else { return }
        confirmTimer?.cancel(); confirmTimer = nil
        let askedAbout = pendingTarget
        pendingConfirmation = nil; pendingAction = nil; pendingTarget = nil
        guard let c = client else { return }
        c.reportConfirmation(actionID: pc.actionID, decision: decision)
        if approved, let resolve = targetResolver, p.type == "type_text" || p.type == "key_press" {
            // Pressing Allow can give the bar the keyboard. Let go, and read the focus off the main thread, where the
            // resolver waits for it to be back in the user's app. run() checks again that nothing was stopped meanwhile.
            onYieldKeyboard?()
            Task.detached(priority: .userInitiated) { [weak self] in
                let now = resolve(p)
                await self?.finishApproval(p, action, point, c, same: now == askedAbout)
            }
        } else if approved {
            finishApproval(p, action, point, c, same: targetResolver.map { $0(p) == askedAbout } ?? true)
        } else {
            setProposalFootnote(p.actionID, "Not done: \(reason)")
            onCue?(OverlayCue(kind: .refused, point: point, label: "Not done"))
            c.reportResult(actionID: p.actionID, status: "denied", detail: reason)
        }
    }

    private func finishApproval(_ p: ActionProposal, _ action: ExecAction, _ point: CGPoint?, _ c: BrainClient, same: Bool) {
        guard c === client else { return }
        guard !same else { return run(p, action, point, c) }
        let why = "the target changed while waiting for your approval"
        setProposalFootnote(p.actionID, "Not done: \(why)")
        onCue?(OverlayCue(kind: .refused, point: point, label: "Not done"))
        c.reportResult(actionID: p.actionID, status: "denied", detail: why)
    }

    /// Last checks, then the executor. Never runs unless the session is active right now and the proposal is fresh.
    private func run(_ p: ActionProposal, _ action: ExecAction, _ point: CGPoint?, _ c: BrainClient) {
        guard let executor else { return }
        guard safety.state == .active, linkUp else {
            setProposalFootnote(p.actionID, "Not done: the session isn't active")
            c.reportResult(actionID: p.actionID, status: "denied", detail: "session not active"); return
        }
        guard (p.instructionID == nil || p.instructionID == currentAssistantID), !withdrawnActions.contains(p.actionID) else { return setProposalFootnote(p.actionID, "Not done: no longer needed") }
        guard Envelope.nowMs() < p.expiresAtMs else {
            setProposalFootnote(p.actionID, "Not done: the proposal expired")
            c.reportResult(actionID: p.actionID, status: "expired", detail: "proposal expired before execution"); return
        }
        if let start = requestStart, firstActionMs == nil {
            firstActionMs = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
        }
        onCue?(OverlayCue(kind: .executing, point: point, label: Self.describe(p)))
        switch action {
        case .openApp, .closeApp, .openURL:
            // Launching can take seconds. Off the main thread, so Stop and Pause keep responding meanwhile.
            let opener = executor.opener
            Task.detached(priority: .userInitiated) { [weak self] in
                let r: ExecResult = switch action {
                case .openApp(let app): opener.openApp(named: app)
                case .closeApp(let app): opener.closeApp(named: app)
                case .openURL(let url, let app): opener.openURL(url, inApp: app)
                default: ExecResult(ok: false, via: "none", error: "not a launch action")
                }
                await self?.finishRun(p, point, c, r)
            }
        default:
            finishRun(p, point, c, executor.execute(action))
        }
    }

    private func finishRun(_ p: ActionProposal, _ point: CGPoint?, _ c: BrainClient, _ r: ExecResult) {
        guard c === client, safety.state == .active, !withdrawnActions.contains(p.actionID),
              p.instructionID == nil || p.instructionID == currentAssistantID else {
            setProposalFootnote(p.actionID, "Request ended while the action was running")
            return
        }
        setProposalFootnote(p.actionID, r.ok ? "Done (\(r.via))" : "Failed: \(r.error ?? "unknown error")")
        onCue?(OverlayCue(kind: r.ok ? .done : .refused, point: point, label: r.ok ? "Done" : "Failed"))
        c.reportResult(actionID: p.actionID, status: r.ok ? "executed" : "failed", detail: r.ok ? r.via : r.error)
    }

    // MARK: Takeover

    /// The user moved the mouse, clicked, scrolled or typed (input not tagged as Skydrive's own).
    /// While an instruction is running, that pauses the session (Skydive: "moving the mouse pauses").
    public func userInputDetected(reason: String = "input") {
        guard phase == .active, currentAssistantID != nil || pendingConfirmation != nil, let c = client else { return }
        c.userTookOver()
        note("You took over (\(reason)). Skydrive paused. Press Continue when you're ready.", kind: .notice)
        sync()
    }

    public func setExecutionEnabled(_ on: Bool) {
        executionEnabled = on
        UserDefaults.standard.set(on, forKey: Prefs.executionEnabled)
    }

    public func setObservationEnabled(_ on: Bool) {
        observationEnabled = on
        UserDefaults.standard.set(on, forKey: Prefs.observationEnabled)
        sync()
    }

    public func setSafetyMode(_ mode: SafetyMode) {
        safetyMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Prefs.safetyMode)
        client?.setSafetyMode(mode)
    }
}
