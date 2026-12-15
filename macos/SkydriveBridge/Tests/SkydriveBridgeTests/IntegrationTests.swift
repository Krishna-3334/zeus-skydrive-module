// End-to-end tests: BrainSupervisor launches the REAL Node brain runner (src/brain/run.js) with the scripted
// test planner in test/fixtures/e2e-brain.mjs, and BrainClient talks to it over the real WebSocket.
// No screen capture, no input execution, no API keys. Each test uses its own lock file, port and in-memory secret.
import Testing
import Foundation
@testable import SkydriveProtocol
@testable import SkydriveSafety
@testable import SkydriveBrainClient

let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
let fixture = repoRoot.appendingPathComponent("test/fixtures/e2e-brain.mjs")

func findNode() -> URL? {
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    for dir in (path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]) {
        let u = URL(fileURLWithPath: dir).appendingPathComponent("node")
        if FileManager.default.isExecutableFile(atPath: u.path) { return u }
    }
    return nil
}

/// A port that was free a moment ago (bind to 0, read it back, close).
func freePort() -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
    var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_addr.s_addr = inet_addr("127.0.0.1"); addr.sin_port = 0
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    return Int(UInt16(bigEndian: addr.sin_port))
}

/// Records every client event so tests can wait for one.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock(); private var items: [BrainEvent] = []
    init(_ client: BrainClient) { Task { for await e in client.events { self.lock.withLock { self.items.append(e) } } } }
    var all: [BrainEvent] { lock.withLock { items } }
    func count(_ match: (BrainEvent) -> Bool) -> Int { all.filter(match).count }
    @discardableResult
    func wait(_ what: String, timeout: Double = 8, atLeast n: Int = 1, _ match: @escaping (BrainEvent) -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if count(match) >= n { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
        Issue.record("timed out waiting for \(what); events: \(all.map { "\($0)".prefix(80) })")
        return false
    }
}

private func isMsg(_ type: String, state: String? = nil) -> @Sendable (BrainEvent) -> Bool {
    { if case .message(let e) = $0, e.type == type, state == nil || e.data["state"]?.string == state { return true }; return false }
}
private let isConnected: @Sendable (BrainEvent) -> Bool = { if case .connected = $0 { return true }; return false }
private let isReconnecting: @Sendable (BrainEvent) -> Bool = { if case .reconnecting = $0 { return true }; return false }
private let isReattached: @Sendable (BrainEvent) -> Bool = { if case .reattached = $0 { return true }; return false }
private let isSessionLost: @Sendable (BrainEvent) -> Bool = { if case .sessionLost = $0 { return true }; return false }
private let isPermanent: @Sendable (BrainEvent) -> Bool = { if case .permanentlyUnavailable = $0 { return true }; return false }
private let isDisconnected: @Sendable (BrainEvent) -> Bool = { if case .disconnected = $0 { return true }; return false }

private struct Harness {
    let dir: URL, port: Int, secret: String, supervisor: BrainSupervisor
    init(graceMs: Int = 30_000) throws {
        guard let node = findNode() else { throw BrainSupervisor.SupervisorError.untrustedExecutable("node not found on PATH") }
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        port = freePort()
        secret = try InMemorySecretStore().loadOrCreate()
        var c = BrainSupervisor.Config(nodeExecutable: node, script: fixture, allowedRoot: repoRoot, lockFile: dir.appendingPathComponent("brain.lock"), port: port)
        c.extraEnvironment = ["SKYDRIVE_BRAIN_HEARTBEAT_MS": "500", "SKYDRIVE_BRAIN_RECONNECT_GRACE_MS": String(graceMs)]
        supervisor = BrainSupervisor(config: c)
    }
    var url: URL { URL(string: "ws://127.0.0.1:\(port)/v1/brain")! }
    func client(secret: String? = nil, policy: ReconnectPolicy = ReconnectPolicy(initialDelay: 0.1, maxDelay: 0.5, maxAttempts: 40)) -> BrainClient {
        BrainClient(url: url, secret: secret ?? self.secret, clientName: "integration-test", policy: policy)
    }
    func cleanup() { supervisor.stop(); try? FileManager.default.removeItem(at: dir) }

    /// connect → session.create → session.start → active
    func activeSession(_ c: BrainClient, _ log: EventLog) async {
        c.connect()
        await log.wait("connected", isConnected)
        c.createSession()
        await log.wait("session.created", isMsg("session.created"))
        c.startSession()
        await log.wait("active", isMsg("session.state", state: "active"))
    }
}

@Suite(.serialized) struct BrainIntegration {

    // Scenarios 1–6, 14 and shutdown during reconnection.
    @Test func startAuthenticateStreamAndShutDownGracefully() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let running = try h.supervisor.ensureRunning(secret: h.secret)
        #expect(running.origin == .spawned); #expect(running.port == h.port)
        let lockText = try String(contentsOf: h.dir.appendingPathComponent("brain.lock"), encoding: .utf8)
        #expect(!lockText.contains(h.secret), "the lock file must never contain the secret")

        let c = h.client(); let log = EventLog(c)
        await h.activeSession(c, log)
        guard case .connected(let v, _)? = log.all.first(where: isConnected) else { Issue.record("no connected event"); return }
        #expect(v == 1, "negotiated protocol v1")

        _ = c.sendInstruction("hello brain")
        await log.wait("text delta", isMsg("ai.text.delta"))
        await log.wait("completed", isMsg("instruction.completed"))
        let streamed = log.all.compactMap { if case .message(let e) = $0, e.type == "ai.text.delta" { return e.data["delta"]?.string }; return nil }.joined()
        #expect(streamed == "Scripted fixture reply to: hello brain")

        // Graceful brain shutdown: the client is told, pauses, and starts reconnecting.
        h.supervisor.stop()
        #expect(h.supervisor.running == nil)
        #expect(!FileManager.default.fileExists(atPath: h.dir.appendingPathComponent("brain.lock").path), "lock released on graceful exit")
        await log.wait("brain.shutdown", isMsg("brain.shutdown"))
        await log.wait("reconnecting", isReconnecting)
        #expect(c.safety.state == .paused)

        // App shutdown during reconnection stops all further attempts.
        c.shutdown()
        let before = log.count(isReconnecting)
        try await Task.sleep(nanoseconds: 800_000_000)
        #expect(log.count(isReconnecting) == before, "no reconnection attempts after shutdown()")
        #expect(log.count(isConnected) == 1)
    }

    // Scenarios 7–11.
    @Test func interruptionReconnectsReattachesAndStaysPausedUntilExplicitResume() async throws {
        let h = try Harness(); defer { h.cleanup() }
        _ = try h.supervisor.ensureRunning(secret: h.secret)
        let c = h.client(); let log = EventLog(c)
        await h.activeSession(c, log)
        let sessionBefore = c.currentSessionID

        c.dropConnectionForTesting()
        await log.wait("reconnecting", isReconnecting)
        await log.wait("second connect", atLeast: 2, isConnected)
        await log.wait("reattached", isReattached)
        #expect(c.currentSessionID == sessionBefore, "same session after reattach")
        #expect(c.safety.state == .paused, "never resumes automatically")
        guard case .reattached(let brainState)? = log.all.first(where: isReattached) else { return }
        #expect(brainState == "paused", "brain also paused the session on reattach")

        let actives = log.count(isMsg("session.state", state: "active"))
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(log.count(isMsg("session.state", state: "active")) == actives, "nothing resumes on its own")

        #expect(c.resume(), "explicit user resume")
        await log.wait("active again", atLeast: actives + 1, isMsg("session.state", state: "active"))
        #expect(c.safety.state == .active)
        c.shutdown()
    }

    // Scenarios 12, 13 and 15: crash, local emergency stop while the brain is gone, restart, session lost.
    @Test func crashEmergencyStopWhileDisconnectedRestartAndSessionLost() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let crashed = CrashFlag()
        h.supervisor.onCrash = { _ in crashed.set() }
        _ = try h.supervisor.ensureRunning(secret: h.secret)
        let c = h.client(policy: ReconnectPolicy(initialDelay: 0.2, maxDelay: 0.4, maxAttempts: 60)); let log = EventLog(c)
        await h.activeSession(c, log)

        h.supervisor.crashForTesting()
        await log.wait("disconnected", isDisconnected)
        let deadline = Date().addingTimeInterval(3); while !crashed.value, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(crashed.value, "supervisor detected the crash")
        #expect(c.safety.state == .paused, "brain loss pauses execution")

        c.emergencyStop(reason: "user pressed stop while the brain was down")
        #expect(c.safety.state == .halted, "emergency stop is immediate and local, with no brain")

        let restarted = try h.supervisor.ensureRunning(secret: h.secret)
        #expect(restarted.port == h.port)
        await log.wait("reconnected to restarted brain", atLeast: 2, isConnected)
        await log.wait("session lost (new brain has no sessions)", isSessionLost)
        #expect(c.currentSessionID == nil)
        #expect(c.safety.state == .halted, "a reconnect never clears a local halt")
        c.shutdown()
    }

    // Scenario 15 with a surviving brain: the stop pressed while disconnected reaches the brain after reattach.
    @Test func emergencyStopDuringDisconnectionIsDeliveredAfterReattach() async throws {
        let h = try Harness(); defer { h.cleanup() }
        _ = try h.supervisor.ensureRunning(secret: h.secret)
        let c = h.client(policy: ReconnectPolicy(initialDelay: 0.6, maxDelay: 0.6, jitter: 0, maxAttempts: 10)); let log = EventLog(c)
        await h.activeSession(c, log)
        c.dropConnectionForTesting()
        await log.wait("disconnected", isDisconnected)
        c.emergencyStop(reason: "stop while offline")
        #expect(c.safety.state == .halted)
        await log.wait("reattached", isReattached)
        await log.wait("brain stopped the session", isMsg("session.state", state: "stopped"))
        #expect(!c.resume(), "a halted session cannot be resumed")
        c.shutdown()
    }

    // Scenario 16.
    @Test func sessionExpiresIfClientStaysAwayPastGrace() async throws {
        let h = try Harness(graceMs: 200); defer { h.cleanup() }
        _ = try h.supervisor.ensureRunning(secret: h.secret)
        let c = h.client(policy: ReconnectPolicy(initialDelay: 1.0, maxDelay: 1.0, jitter: 0, maxAttempts: 5)); let log = EventLog(c)
        await h.activeSession(c, log)
        c.dropConnectionForTesting()
        await log.wait("session lost after grace", isSessionLost)
        #expect(log.count(isReattached) == 0)
        #expect(c.currentSessionID == nil)
        #expect(c.safety.state == .paused)
        #expect(!c.resume())
        c.shutdown()
    }

    // Scenario 17.
    @Test func invalidSecretIsPermanentAndNeverRetried() async throws {
        let h = try Harness(); defer { h.cleanup() }
        _ = try h.supervisor.ensureRunning(secret: h.secret)
        let c = h.client(secret: String(repeating: "cd", count: 32)); let log = EventLog(c)
        c.connect()
        await log.wait("permanently unavailable", isPermanent)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(log.count(isReconnecting) == 0, "bad credentials are not retried")
        #expect(log.count(isConnected) == 0)
        c.shutdown()
    }

    // Scenario 18.
    @Test func secondSupervisorAdoptsInsteadOfStartingADuplicate() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let first = try h.supervisor.ensureRunning(secret: h.secret)
        let other = BrainSupervisor(config: h.supervisor.config)
        let second = try other.ensureRunning(secret: h.secret)
        #expect(second.origin == .adopted)
        #expect(second.pid == first.pid); #expect(second.port == first.port)
        other.stop() // forgetting an adopted brain must not kill it
        #expect(kill(first.pid, 0) == 0, "adopted brain still running")
    }

    @Test func unreachableBrainBecomesPermanentlyUnavailable() async throws {
        let c = BrainClient(url: URL(string: "ws://127.0.0.1:\(freePort())/v1/brain")!, secret: String(repeating: "ab", count: 32),
                            policy: ReconnectPolicy(initialDelay: 0.05, maxDelay: 0.1, maxAttempts: 3))
        let log = EventLog(c)
        c.connect()
        await log.wait("permanent after 3 attempts", isPermanent)
        #expect(log.count(isReconnecting) == 3)
        c.shutdown()
    }
}

private final class CrashFlag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    func set() { lock.withLock { v = true } }
    var value: Bool { lock.withLock { v } }
}
