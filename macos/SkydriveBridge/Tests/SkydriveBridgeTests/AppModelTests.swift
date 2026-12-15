// Stage 4: application state machine and AppModel integration.
// AppModel runs against the REAL production entry point src/brain/main.js, started by BrainSupervisor with
// SKYDRIVE_BRAIN_PLANNER=scripted (scripted test planner, not AI). Temporary lock file, free port and an
// in-memory secret: no Keychain, no API keys, no screen capture, no input execution, no permissions.
import Testing
import Foundation
@testable import SkydriveSafety
@testable import SkydriveBrainClient
@testable import SkydriveAppCore

// MARK: - Pure state machine

@Suite struct PhaseDerivation {
    func up(_ session: String? = nil, local: LocalSessionState = .idle) -> AppFacts {
        var f = AppFacts(); f.brain = .running; f.link = .up
        if let session { f.hasSession = true; f.brainSessionState = session }
        f.local = local
        return f
    }

    @Test func startingConnectingReady() {
        var f = AppFacts()
        #expect(f.phase == .disconnected(nil))
        f.brain = .starting; #expect(f.phase == .starting)
        f.brain = .running; f.link = .connecting; #expect(f.phase == .connecting)
        f.link = .up; #expect(f.phase == .ready)
    }

    @Test func activeNeedsLinkBrainAndLocalAgreement() {
        #expect(up("active", local: .active).phase == .active)
        #expect(up("active", local: .paused).phase == .paused, "local pause wins before the brain confirms")
        #expect(up("idle", local: .active).phase == .ready, "not Active until the brain confirms")
        var f = up("active", local: .active); f.link = .reconnecting(2)
        #expect(f.phase == .reconnecting(attempt: 2), "never Active without a link")
        f.link = .unavailable("gone"); #expect(f.phase == .disconnected("gone"))
        f = up("active", local: .active); f.brain = .failed("crashed")
        #expect(f.phase == .error("crashed"), "never Active without a brain")
    }

    @Test func haltWinsOverEverything() {
        var f = up("active", local: .halted); f.haltReason = "Esc pressed twice"
        #expect(f.phase == .stopped("Esc pressed twice"))
        f.link = .reconnecting(1); #expect(f.phase == .stopped("Esc pressed twice"))
        f.brain = .failed("x"); #expect(f.phase == .stopped("Esc pressed twice"))
        f.brainSessionState = "active"; f.link = .up; f.brain = .running
        #expect(f.phase == .stopped("Esc pressed twice"), "brain saying active cannot clear a local halt")
    }

    @Test func endedSessionsShowStopped() {
        var f = up("stopped"); f.endReason = "Session ended: user"
        #expect(f.phase == .stopped("Session ended: user"))
        f = up(); f.endReason = "Session ended: expired"
        #expect(f.phase == .stopped("Session ended: expired"))
        #expect(up("paused", local: .paused).phase == .paused)
    }
}

// MARK: - AppModel against the real brain

final class FakeLauncher: BrainLauncher, @unchecked Sendable {
    var onCrash: (@Sendable (Int32) -> Void)?
    let error: Error
    init(_ error: Error) { self.error = error }
    func ensureRunning(secret: String) throws -> BrainSupervisor.Running { throw error }
    func stop() {}
}

@MainActor
private final class ModelHarness {
    let dir: URL
    var settings: BrainLaunchSettings
    let store = InMemorySecretStore()
    var phases: [AppPhase] = []
    var factsCallbacks = 0
    lazy var model: AppModel = {
        let m = AppModel(secretStore: store, makeLauncher: { [settings] in try settings.supervisor(planner: .scripted) })
        m.onFactsChange = { [weak self] f in self?.factsCallbacks += 1; if self?.phases.last != f.phase { self?.phases.append(f.phase) } }
        return m
    }()

    init() throws {
        guard let node = findNode() else { throw LaunchConfigError.nodeNotFound }
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-app-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        settings = BrainLaunchSettings(repoRoot: repoRoot, node: node)
        settings.port = freePort()
        settings.lockFile = dir.appendingPathComponent("brain.lock")
    }

    func cleanup() { model.shutdown(); try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    func until(_ what: String, timeout: Double = 8, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
        Issue.record("timed out waiting for \(what); phase \(model.phase), transcript \(model.transcript.map(\.text))")
        return false
    }

    func ready() async { model.startBrain(); await until("ready") { model.phase == .ready } }
    func active() async {
        await ready()
        model.startSession()
        await until("active") { model.phase == .active }
    }
}

@Suite(.serialized) @MainActor struct AppModelIntegration {

    @Test func startsBrainConnectsAndShowsReady() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        h.model.startBrain()
        #expect(h.model.phase == .starting)
        await h.until("ready") { h.model.phase == .ready }
        #expect(h.model.brainInfo?.origin == .spawned)
        #expect(h.model.isScriptedPlanner, "brain reports its planner; the UI labels it as not AI")
        #expect(h.phases.contains(.starting)); #expect(h.phases.contains(.connecting))
        #expect(h.factsCallbacks > 0, "UI sync callback fires")
    }

    @Test func typingInReadyStartsASessionAndStreamsTheReply() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        await h.ready()
        #expect(h.model.send("open my calendar"))
        await h.until("reply complete") { h.model.transcript.contains { $0.kind == .assistant && $0.done } }
        let reply = h.model.transcript.first { $0.kind == .assistant }
        #expect(reply?.text == "Scripted fixture reply to: open my calendar")
        #expect(reply?.footnote == "fixture finished")
        #expect(h.model.transcript.first { $0.kind == .user }?.text == "open my calendar")
        #expect(h.model.phase == .active)
        #expect(h.phases.contains(.active))
    }

    @Test func pauseAndContinue() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        await h.active()
        h.model.pause()
        #expect(h.model.phase == .paused, "pause is local and immediate")
        await h.until("brain paused") { h.model.facts.brainSessionState == "paused" }
        #expect(!h.model.send("ignored while paused"))
        h.model.resume()
        await h.until("active again") { h.model.phase == .active }
    }

    @Test func stopIsStickyUntilANewSession() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        await h.active()
        h.model.stop()
        #expect(h.model.phase == .stopped("Stopped by you"), "stop is immediate, before the brain answers")
        await h.until("brain stopped the session") { h.model.facts.brainSessionState == "stopped" }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.model.phase == .stopped("Stopped by you"), "no event clears the stop")
        h.model.resume()
        #expect(h.model.phase == .stopped("Stopped by you"), "Continue cannot undo a stop")
        #expect(h.model.canStartSession)
        h.model.startSession()
        await h.until("new session active") { h.model.phase == .active }
    }

    @Test func escTwiceIsAnEmergencyStopAndOneEscIsNot() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        await h.active()
        h.model.escapePressed(at: 100)
        #expect(h.model.phase == .active)
        h.model.escapePressed(at: 102) // too slow
        #expect(h.model.phase == .active)
        h.model.escapePressed(at: 102.5)
        #expect(h.model.phase == .stopped("Esc pressed twice"))
        await h.until("brain told") { h.model.facts.brainSessionState == "stopped" }
    }

    @Test func emergencyStopWorksWithNoBrainAtAll() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        h.model.emergencyStop(reason: "panic")
        #expect(h.model.phase == .stopped("panic"))
        #expect(h.model.safety.state == .halted)
    }

    @Test func proposalsAreShownButNeverExecuted() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        await h.active()
        #expect(h.model.send("[propose] click send"))
        await h.until("instruction done") { h.model.transcript.contains { $0.kind == .assistant && $0.done } }
        let p = h.model.transcript.first { $0.kind == .proposal }
        #expect(p?.text.contains("click at (100, 200)") == true)
        #expect(p?.footnote?.contains("needs your confirmation") == true, "unverified target needs confirmation")
        #expect(p?.footnote?.contains("Not executed") == true)
        #expect(h.model.transcript.first { $0.kind == .assistant }?.footnote == "fixture finished; client reported skipped")
    }

    @Test func adoptsAnAlreadyRunningBrain() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        let external = try h.settings.supervisor(planner: .scripted)
        let first = try external.ensureRunning(secret: try h.store.loadOrCreate())
        defer { external.stop() }
        await h.ready()
        #expect(h.model.brainInfo?.origin == .adopted)
        #expect(h.model.brainInfo?.pid == first.pid)
        h.model.shutdown()
        #expect(kill(first.pid, 0) == 0, "quitting the app leaves an adopted brain running")
    }

    @Test func adoptedBrainWithOtherCredentialsShowsDisconnected() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        let external = try h.settings.supervisor(planner: .none)
        _ = try external.ensureRunning(secret: String(repeating: "cd", count: 32))
        defer { external.stop() }
        h.model.startBrain()
        await h.until("disconnected") { if case .disconnected(let r?) = h.model.phase { return r.contains("different credentials") }; return false }
    }

    @Test func crashShowsReconnectingRestartsAndEndsTheSession() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        await h.active()
        let pid = try #require(h.model.brainInfo?.pid)
        kill(pid, SIGKILL)
        await h.until("restarted brain") { h.model.brainInfo != nil && h.model.brainInfo?.pid != pid }
        await h.until("session lost") { if case .stopped(let r) = h.model.phase { return r.hasPrefix("Session ended") }; return false }
        #expect(h.phases.contains { if case .reconnecting = $0 { return true }; return false } || h.phases.contains(.disconnected(nil)),
                "the loss is shown before recovery")
        #expect(!h.phases.dropFirst(h.phases.firstIndex { if case .reconnecting = $0 { true } else { false } } ?? h.phases.count).contains(.active),
                "never Active after the crash without a new session")
        h.model.startSession()
        await h.until("new session on restarted brain") { h.model.phase == .active }
    }

    @Test func emergencyStopWhileReconnectingStaysStopped() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        await h.active()
        let pid = try #require(h.model.brainInfo?.pid)
        kill(pid, SIGKILL)
        await h.until("lost link") { h.model.facts.link != .up }
        h.model.emergencyStop(reason: "stop while the brain is down")
        #expect(h.model.phase == .stopped("stop while the brain is down"))
        await h.until("brain back") { h.model.linkUp }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(h.model.phase == .stopped("stop while the brain is down"))
    }

    @Test func launchFailureShowsError() async throws {
        let failing = AppModel(secretStore: InMemorySecretStore(), makeLauncher: { throw LaunchConfigError.nodeNotFound })
        failing.startBrain()
        guard case .error(let m) = failing.phase else { Issue.record("expected error, got \(failing.phase)"); return }
        #expect(m.contains("Node.js was not found"))

        let refusing = AppModel(secretStore: InMemorySecretStore(), makeLauncher: { FakeLauncher(BrainSupervisor.SupervisorError.untrustedScript("outside allowed root")) })
        refusing.startBrain()
        let end = Date().addingTimeInterval(3)
        while Date() < end, refusing.phase == .starting { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(refusing.phase == .error("refusing brain script: outside allowed root"))
    }

    @Test func shutdownStopsTheBrainWeStarted() async throws {
        let h = try ModelHarness(); defer { h.cleanup() }
        await h.active()
        let pid = try #require(h.model.brainInfo?.pid)
        h.model.shutdown()
        #expect(h.model.phase == .disconnected(nil))
        #expect(kill(pid, 0) != 0, "spawned brain is gone")
        #expect(!FileManager.default.fileExists(atPath: h.settings.lockFile.path), "lock released")
    }
}
