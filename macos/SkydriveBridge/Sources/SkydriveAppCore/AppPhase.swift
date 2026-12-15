import Foundation
import SkydriveSafety

/// What the UI shows. Never stored: always derived from `AppFacts`, so it cannot drift from the real
/// connection, session and safety state.
public enum AppPhase: Equatable, Sendable {
    case starting
    case disconnected(String?)
    case connecting
    case ready
    case active
    case paused
    case reconnecting(attempt: Int)
    case stopped(String)
    case error(String)

    public var title: String {
        switch self {
        case .starting: "Starting"
        case .disconnected: "Disconnected"
        case .connecting: "Connecting"
        case .ready: "Ready"
        case .active: "Active"
        case .paused: "Paused"
        case .reconnecting: "Reconnecting"
        case .stopped: "Stopped"
        case .error: "Error"
        }
    }

    public var detail: String? {
        switch self {
        case .disconnected(let r): r
        case .reconnecting(let n): "Attempt \(n)"
        case .stopped(let r): r
        case .error(let r): r
        default: nil
        }
    }
}

/// The underlying facts. Each one is set by exactly one source (supervisor, socket, brain session, local safety).
public struct AppFacts: Equatable, Sendable {
    public enum Brain: Equatable, Sendable { case notStarted, starting, running, failed(String) }
    public enum Link: Equatable, Sendable { case down, connecting, up, reconnecting(Int), unavailable(String) }

    public var brain: Brain = .notStarted
    public var link: Link = .down
    /// A session exists on the brain and this client holds its token.
    public var hasSession = false
    /// The brain's last reported session state: idle, active, paused, stopped, expired.
    public var brainSessionState: String?
    /// Swift's own safety state. Authoritative for halts.
    public var local: LocalSessionState = .idle
    public var haltReason: String?
    /// Why the last session ended (user stop, session lost). Cleared only by starting a new session.
    public var endReason: String?

    public init() {}

    /// Priority order matters:
    /// 1. A local halt (emergency stop) wins over everything, including a dead connection.
    /// 2. Brain process problems, then connection problems.
    /// 3. Only with a live link AND a brain-confirmed active session AND a locally active state is it Active.
    public var phase: AppPhase {
        if local == .halted { return .stopped(haltReason ?? "Emergency stop") }
        switch brain {
        case .notStarted: return .disconnected(nil)
        case .starting: return .starting
        case .failed(let m): return .error(m)
        case .running: break
        }
        switch link {
        case .unavailable(let r): return .disconnected(r)
        case .reconnecting(let n): return .reconnecting(attempt: n)
        case .connecting: return .connecting
        case .down: return .disconnected(nil)
        case .up: break
        }
        guard hasSession else { return endReason.map { .stopped($0) } ?? .ready }
        switch brainSessionState {
        case "active": return local == .active ? .active : .paused
        case "paused": return .paused
        case "stopped", "expired": return .stopped(endReason ?? "Session ended")
        default: return .ready
        }
    }
}
