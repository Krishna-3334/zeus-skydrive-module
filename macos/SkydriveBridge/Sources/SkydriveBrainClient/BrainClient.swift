import Foundation
import SkydriveProtocol
import SkydriveSafety

public enum BrainEvent: Sendable {
    case connected(version: Int, heartbeatMs: Int)
    case message(Envelope)
    case proposal(ActionProposal, GateDecision)
    case disconnected(reason: String)
    case reconnecting(attempt: Int, delay: Double)
    /// Reattached after a reconnect. The local state is always paused; only `resume()` continues.
    case reattached(state: String)
    /// The previous session no longer exists on the brain (expired, brain restarted, or stopped).
    case sessionLost(reason: String)
    /// Retrying cannot help (bad secret, version mismatch) or the retry budget is spent.
    case permanentlyUnavailable(reason: String)
    case brainError(code: String, message: String)
}

public enum BrainClientError: Error, CustomStringConvertible {
    case secretUnavailable(String), notConnected, handshake(String)
    public var description: String {
        switch self {
        case .secretUnavailable(let s): "secret unavailable: \(s)"
        case .notConnected: "not connected to the brain"
        case .handshake(let s): "handshake failed: \(s)"
        }
    }
}

/// Reads a per-installation secret FILE (manual `npm run brain` mode). Refuses files readable by others.
/// App-managed mode uses `SecretStore` (Keychain) and provisions the brain over stdin instead.
public enum BrainSecret {
    public static var defaultPath: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ZeusSkydrive/brain.secret")
    }
    public static func load(from url: URL = defaultPath) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o777
        guard perms & 0o077 == 0 else { throw BrainClientError.secretUnavailable("permissions must be 0600") }
        let s = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 64, Data(hexString: s) != nil else { throw BrainClientError.secretUnavailable("malformed") }
        return s
    }
}

/// Connection to the local brain with automatic, bounded reconnection and safe session reattachment.
///
/// Threading: every piece of mutable state is confined to `q`, which is also the URLSession delegate queue,
/// so socket callbacks and API calls are serialized. Safety transitions happen synchronously in
/// `SafetyController` on the caller's thread BEFORE anything is sent, so stop/pause never wait on the network.
public final class BrainClient: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    public let safety: SafetyController
    public let events: AsyncStream<BrainEvent>
    public var policy: ReconnectPolicy
    public var autoReconnect = true
    /// Resolves the trusted Accessibility target for a proposal. nil (default) = targets unverified,
    /// so pointer and typing actions require confirmation in strict mode.
    public var targetResolver: (@Sendable (ActionProposal) -> InspectedElement?)?
    public func setSafetyMode(_ mode: SafetyMode) {
        q.async { [self] in gate.mode = mode }
    }
    public func setAXTrusted(_ trusted: Bool) {
        q.async { [self] in gate.axTrusted = trusted }
    }

    private let url: URL
    private let secret: String
    private let clientName: String
    private let continuation: AsyncStream<BrainEvent>.Continuation
    private let q = DispatchQueue(label: "skydrive.brain-client")
    private lazy var urlSession: URLSession = {
        let oq = OperationQueue(); oq.underlyingQueue = q; oq.maxConcurrentOperationCount = 1
        return URLSession(configuration: .ephemeral, delegate: self, delegateQueue: oq)
    }()

    // --- state confined to q ---
    private var task: URLSessionWebSocketTask?
    private var generation = 0
    private var linkUp = false
    private var userClosed = false
    private var attempt = 0
    private var fatalReason: String?
    private var reconnectWork: DispatchWorkItem?
    private var watchdog: DispatchSourceTimer?
    private var handshakeTimer: DispatchWorkItem?
    private var lastBrainMessage = Date()
    private var gate = ActionGate()
    private var sessionID: String?
    private var sessionToken: String?
    private var reattaching = false
    private var pendingEmergencyStop: String?

    public init(url: URL = BrainProtocol.defaultURL, secret: String, safety: SafetyController = SafetyController(),
                clientName: String = "skydrive-macos", policy: ReconnectPolicy = ReconnectPolicy()) {
        self.url = url; self.secret = secret; self.safety = safety; self.clientName = clientName; self.policy = policy
        var c: AsyncStream<BrainEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c
        super.init()
    }

    public var currentSessionID: String? { q.sync { sessionID } }
    public var isConnected: Bool { q.sync { linkUp } }

    // MARK: - Lifecycle

    public func connect() {
        q.async { [self] in
            userClosed = false; attempt = 0; fatalReason = nil
            reconnectWork?.cancel(); reconnectWork = nil
            open()
        }
    }

    /// Stops the connection and any pending reconnection. Safe to call during reconnection and at app shutdown.
    /// The local safety state is NOT changed here; emergency stop remains available.
    public func shutdown() {
        q.sync {
            userClosed = true
            reconnectWork?.cancel(); reconnectWork = nil
            tearDown()
            generation += 1
        }
        continuation.yield(.disconnected(reason: "client shut down"))
        continuation.finish()
    }

    /// Cancel automatic reconnection without closing a live connection.
    public func cancelReconnection() { q.async { [self] in reconnectWork?.cancel(); reconnectWork = nil; attempt = 0 } }

    private func open() {
        dispatchPrecondition(condition: .onQueue(q))
        generation += 1
        let gen = generation
        let t = urlSession.webSocketTask(with: url) // native client: no Origin header
        t.maximumMessageSize = 64 * 1024 * 1024
        task = t
        t.resume()
        receive(gen)
        let hs = DispatchWorkItem { [weak self] in self?.lost(.transient("handshake timeout"), gen: gen) }
        handshakeTimer = hs
        q.asyncAfter(deadline: .now() + 5, execute: hs)
    }

    private func tearDown() {
        handshakeTimer?.cancel(); handshakeTimer = nil
        watchdog?.cancel(); watchdog = nil
        task?.cancel(with: .normalClosure, reason: nil); task = nil
        linkUp = false; reattaching = false
    }

    /// Single exit path for every connection loss. Ignores callbacks from older connections.
    private func lost(_ kind: DisconnectKind, gen: Int) {
        dispatchPrecondition(condition: .onQueue(q))
        guard gen == generation, task != nil || linkUp else { return }
        tearDown()
        generation += 1
        safety.brainUnavailable() // never keep acting without the brain
        var kind = kind
        if let f = fatalReason, case .transient = kind { kind = .fatal(f) }
        switch kind {
        case .userInitiated:
            continuation.yield(.disconnected(reason: "closed by client"))
        case .fatal(let why):
            continuation.yield(.disconnected(reason: why))
            continuation.yield(.permanentlyUnavailable(reason: why))
        case .transient(let why):
            continuation.yield(.disconnected(reason: why))
            guard autoReconnect, !userClosed else { return }
            attempt += 1
            guard attempt <= policy.maxAttempts else {
                continuation.yield(.permanentlyUnavailable(reason: "brain unreachable after \(policy.maxAttempts) attempts"))
                return
            }
            let delay = policy.delay(attempt: attempt)
            continuation.yield(.reconnecting(attempt: attempt, delay: delay))
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.userClosed else { return }
                self.reconnectWork = nil
                self.open()
            }
            reconnectWork = work
            q.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Test hook: drop the socket the way a network failure would (not a user close).
    func dropConnectionForTesting() { q.async { [self] in task?.cancel(with: .goingAway, reason: nil) } }

    // MARK: - Commands (safety first, locally)

    @discardableResult
    private func send(_ e: Envelope) -> Bool {
        dispatchPrecondition(condition: .onQueue(q))
        guard let t = task, linkUp, let text = try? e.encoded() else { return false }
        let gen = generation
        t.send(.string(text)) { [weak self] err in
            guard let self, let err else { return }
            self.lost(.transient("send failed: \(err.localizedDescription)"), gen: gen)
        }
        return true
    }

    /// Explicit user action: create a new session (clears a previous halt for the new session).
    public func createSession() {
        safety.beginNewSession()
        q.async { [self] in sessionID = nil; sessionToken = nil; pendingEmergencyStop = nil; send(Envelope(type: "session.create")) }
    }
    public func startSession() {
        safety.activate()
        q.async { [self] in if let s = sessionID { send(Envelope(type: "session.start", session: s)) } }
    }
    public func sendInstruction(_ text: String) -> String {
        let id = Envelope.newID()
        q.async { [self] in
            if let s = sessionID { send(Envelope(type: "instruction.text", session: s, data: ["instruction_id": .string(id), "text": .string(text)])) }
        }
        return id
    }
    public func pause(reason: String = "user") {
        safety.pause()
        q.async { [self] in if let s = sessionID { send(Envelope(type: "session.pause", session: s, data: ["reason": .string(reason)])) } }
    }
    public func userTookOver() {
        safety.pause()
        q.async { [self] in if let s = sessionID { send(Envelope(type: "user.takeover", session: s)) } }
    }
    /// Explicit user action. Only works while connected and attached; never happens automatically.
    @discardableResult
    public func resume() -> Bool {
        q.sync {
            guard linkUp, !reattaching, let s = sessionID, safety.state == .paused, safety.resume() else { return false }
            send(Envelope(type: "session.resume", session: s))
            return true
        }
    }
    /// Emergency stop: halts locally at once, even with no connection. The brain is told now if connected,
    /// otherwise right after the next successful reattach.
    public func emergencyStop(reason: String = "emergency stop") {
        safety.emergencyStop(reason)
        q.async { [self] in
            guard let s = sessionID else { return }
            if linkUp, !reattaching { send(Envelope(type: "safety.emergency_stop", session: s, data: ["reason": .string(reason)])) }
            else { pendingEmergencyStop = reason }
        }
    }
    /// Sends one screen frame as a binary WebSocket message (protocol v1 binary frame).
    /// `completion(true)` once the socket has sent it, `false` if it was not sent (no link, no session, error).
    /// The caller uses the completion for backpressure: at most one frame in flight.
    public func sendFrame(jpeg: Data, frameID: String, seq: Int, capturedAtMs: Int64, width: Int, height: Int, changedRect: [Int]? = nil,
                          completion: @escaping @Sendable (Bool) -> Void) {
        q.async { [self] in
            guard let t = task, linkUp, !reattaching, let s = sessionID,
                  let data = try? BinaryFrame.encode(session: s, frameID: frameID, seq: seq, capturedAt: capturedAtMs,
                                                     width: width, height: height, changedRect: changedRect, image: jpeg) else { completion(false); return }
            t.send(.data(data)) { err in completion(err == nil) }
        }
    }
    public func requestStatus() { q.async { [self] in if let s = sessionID { send(Envelope(type: "session.status", session: s)) } } }
    public func sendSessionConfig(customInstructions: String? = nil, modelSpeed: String? = nil, instantCommands: Bool? = nil, stepDelayMs: Int? = nil) {
        q.async { [self] in
            guard let s = sessionID else { return }
            var d: [String: JSONValue] = [:]
            if let customInstructions { d["custom_instructions"] = .string(customInstructions.protocolPrefix(2000)) }
            if let stepDelayMs { d["step_delay_ms"] = .number(Double(stepDelayMs)) }
            if let modelSpeed { d["model_speed"] = .string(modelSpeed) }
            if let instantCommands { d["instant_commands"] = .bool(instantCommands) }
            guard !d.isEmpty else { return }
            send(Envelope(type: "session.config", session: s, data: d))
        }
    }
    public func sendElements(frameID: String, appName: String, elements: [[String: JSONValue]]) {
        q.async { [self] in
            guard linkUp, !reattaching, let s = sessionID, !(elements.isEmpty && appName.isEmpty) else { return }
            let capped = elements.prefix(60).map { element -> JSONValue in
                var item = element
                if let label = item["label"]?.string { item["label"] = .string(label.protocolPrefix(160)) }
                return .object(item)
            }
            var d: [String: JSONValue] = ["frame_id": .string(frameID), "elements": .array(capped)]
            if !appName.isEmpty { d["app_name"] = .string(appName.protocolPrefix(120)) }
            send(Envelope(type: "context.elements", session: s, data: d))
        }
    }
    public func reportResult(actionID: String, status: String, detail: String? = nil) {
        q.async { [self] in
            guard let s = sessionID else { return }
            var d: [String: JSONValue] = ["action_id": .string(actionID), "status": .string(status)]
            if let detail { d["detail"] = .string(detail.protocolPrefix(500)) }
            send(Envelope(type: "action.result", session: s, data: d))
        }
    }
    public func reportConfirmation(actionID: String, decision: String) {
        q.async { [self] in
            if let s = sessionID { send(Envelope(type: "action.confirmation", session: s, data: ["action_id": .string(actionID), "decision": .string(decision)])) }
        }
    }

    // MARK: - Receiving (on q)

    private func receive(_ gen: Int) {
        task?.receive { [weak self] result in
            guard let self, gen == self.generation else { return }
            switch result {
            case .failure(let err): self.lost(.transient(err.localizedDescription), gen: gen)
            case .success(.string(let text)): self.handle(text); self.receive(gen)
            case .success: self.receive(gen) // the brain never sends binary
            @unknown default: self.receive(gen)
            }
        }
    }

    func handle(_ text: String) {
        dispatchPrecondition(condition: .onQueue(q))
        guard let e = try? Envelope.decode(text), e.v == BrainProtocol.version else { return }
        lastBrainMessage = Date()
        switch e.type {
        case "hello":
            let versions = e.data["versions"]?.array?.compactMap(\.int) ?? []
            guard versions.contains(BrainProtocol.version), let nonce = e.data["server_nonce"]?.string else {
                fatalReason = "brain offers protocol versions \(versions), client needs \(BrainProtocol.supportedVersions)"
                lost(.fatal(fatalReason!), gen: generation); return
            }
            let clientNonce = Auth.newNonce()
            guard let mac = Auth.mac(secretHex: secret, serverNonce: nonce, clientNonce: clientNonce) else {
                fatalReason = "invalid local secret"; lost(.fatal(fatalReason!), gen: generation); return
            }
            sendRaw(Envelope(type: "auth", data: [
                "versions": .array(BrainProtocol.supportedVersions.map { .number(Double($0)) }),
                "client": .object(["name": .string(clientName), "version": .string("0.2.0")]),
                "client_nonce": .string(clientNonce), "mac": .string(mac),
            ]))
        case "welcome":
            handshakeTimer?.cancel(); handshakeTimer = nil
            linkUp = true; attempt = 0
            let hb = e.data["heartbeat_ms"]?.int ?? 10_000
            startWatchdog(heartbeatMs: hb)
            continuation.yield(.connected(version: e.data["version"]?.int ?? 1, heartbeatMs: hb))
            if let s = sessionID, let tok = sessionToken {
                reattaching = true
                send(Envelope(type: "session.attach", session: s, data: ["session_token": .string(tok)]))
            }
        case "heartbeat.ping":
            send(Envelope(type: "heartbeat.pong", data: ["ref": .string(e.id)]))
        case "session.created":
            sessionID = e.session; sessionToken = e.data["session_token"]?.string
            continuation.yield(.message(e))
        case "session.state":
            let st = e.data["state"]?.string ?? "unknown"
            if reattaching {
                reattaching = false
                // Whatever the brain says, local execution stays paused until the user resumes explicitly.
                safety.brainUnavailable()
                if let why = pendingEmergencyStop, let s = sessionID {
                    pendingEmergencyStop = nil
                    send(Envelope(type: "safety.emergency_stop", session: s, data: ["reason": .string(why)]))
                }
                continuation.yield(.reattached(state: st))
            }
            if st == "expired" { sessionID = nil; sessionToken = nil; continuation.yield(.sessionLost(reason: "session expired")) }
            continuation.yield(.message(e))
        case "action.propose":
            guard let p = ActionProposal(e) else { return }
            let target = targetResolver?(p)
            let decision = gate.evaluate(p, currentSession: sessionID, state: safety.state, nowMs: Envelope.nowMs(), target: target)
            continuation.yield(.proposal(p, decision))
        case "error":
            let code = e.data["code"]?.string ?? "?"
            if ["auth_failed", "unsupported_version", "auth_required"].contains(code) { fatalReason = "\(code): \(e.data["message"]?.string ?? "")" }
            if reattaching, ["unknown_session", "session_closed"].contains(code) {
                reattaching = false; sessionID = nil; sessionToken = nil; pendingEmergencyStop = nil
                continuation.yield(.sessionLost(reason: e.data["message"]?.string ?? code))
            }
            continuation.yield(.brainError(code: code, message: e.data["message"]?.string ?? ""))
        case "brain.shutdown":
            safety.brainUnavailable()
            continuation.yield(.message(e))
        default:
            continuation.yield(.message(e))
        }
    }

    /// Like `send` but allowed before `welcome` (only for `auth`).
    private func sendRaw(_ e: Envelope) {
        guard let t = task, let text = try? e.encoded() else { return }
        t.send(.string(text)) { _ in }
    }

    private func startWatchdog(heartbeatMs: Int) {
        watchdog?.cancel()
        let limit = Double(heartbeatMs) * 3 / 1000
        let gen = generation
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + limit / 3, repeating: max(0.05, limit / 3))
        timer.setEventHandler { [weak self] in
            guard let self, gen == self.generation else { return }
            if Date().timeIntervalSince(self.lastBrainMessage) > limit { self.lost(.transient("brain heartbeat timeout"), gen: gen) }
        }
        timer.resume()
        watchdog = timer
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard webSocketTask === task else { return }
        lost(DisconnectKind.from(closeCode: closeCode.rawValue, reason: reason.map { String(decoding: $0, as: UTF8.self) } ?? ""), gen: generation)
    }
}

// Protocol budgets are UTF-8 bytes. Never split a composed character.
extension String {
    func protocolPrefix(_ maxBytes: Int) -> String {
        guard utf8.count > maxBytes else { return self }
        var used = 0
        return String(prefix { c in
            used += c.utf8.count
            return used <= maxBytes
        })
    }
}
