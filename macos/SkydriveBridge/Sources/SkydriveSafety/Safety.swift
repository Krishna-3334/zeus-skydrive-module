import Foundation
import SkydriveProtocol

/// Esc twice within `window` seconds triggers an emergency stop. Pure logic; works with no brain.
/// Pattern adapted from Freefall's KillSwitch (MIT, Copyright (c) 2026 Freefall contributors); see THIRD_PARTY_NOTICES.md.
public struct KillSwitch: Sendable {
    public let window: Double
    private var lastEscape: Double?
    public init(window: Double = 1.0) { self.window = window }
    /// Returns true when this Esc press triggers the stop.
    public mutating func escapePressed(at t: Double) -> Bool {
        if let last = lastEscape, t - last >= 0, t - last <= window { lastEscape = nil; return true }
        lastEscape = t; return false
    }
}

public enum LocalSessionState: String, Sendable { case idle, active, paused, halted }

public enum RiskLevel: String, Sendable, Comparable {
    case low, medium, high
    var rank: Int { switch self { case .low: 0; case .medium: 1; case .high: 2 } }
    public static func < (a: RiskLevel, b: RiskLevel) -> Bool { a.rank < b.rank }
}

/// An action proposal from the brain, parsed from `action.propose`.
public struct ActionProposal: Sendable, Equatable {
    public var actionID: String, sessionID: String, type: String
    public var params: JSONValue
    public var brainRisk: RiskLevel
    public var brainRequiresConfirmation: Bool
    public var expiresAtMs: Int64
    /// The frame the proposal's pixel coordinates refer to (nil = the latest frame).
    public var frameID: String?

    public init?(_ e: Envelope) {
        guard e.type == "action.propose", let s = e.session, let id = e.data["action_id"]?.string, let type = e.data["type"]?.string,
              let params = e.data["params"], let risk = e.data["risk"], let lvl = risk["level"]?.string.flatMap(RiskLevel.init(rawValue:)),
              let exp = e.data["expires_at"]?.double else { return nil }
        actionID = id; sessionID = s; self.type = type; self.params = params; brainRisk = lvl
        brainRequiresConfirmation = risk["requires_confirmation"]?.bool ?? true
        expiresAtMs = Int64(exp)
        frameID = e.data["frame_id"]?.string
    }
}

public enum GateDecision: Equatable, Sendable {
    case reject(String)
    case needsConfirmation([String])
    case allow
}

/// What Swift itself observed about the element an action targets (via Accessibility).
/// This is TRUSTED input to the gate. The brain's `target_label` is only an UNTRUSTED hint.
public struct InspectedElement: Sendable, Equatable {
    public var role: String          // e.g. AXButton, AXTextField
    public var subrole: String?      // e.g. AXSecureTextField
    public var title: String?
    public var label: String?        // AXDescription
    public var enabled: Bool
    public var pid: Int32
    public var bundleID: String?
    public init(role: String, subrole: String? = nil, title: String? = nil, label: String? = nil, enabled: Bool = true, pid: Int32 = 0, bundleID: String? = nil) {
        self.role = role; self.subrole = subrole; self.title = title; self.label = label; self.enabled = enabled; self.pid = pid; self.bundleID = bundleID
    }
    public var isSecureField: Bool { subrole == "AXSecureTextField" || role == "AXSecureTextField" }
    /// Human-visible name, never the value (values of secure fields are never read).
    public var name: String { [title, label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") }
}

/// Looks up the element at a screen point or the focused element. Implementations must never prompt for
/// permissions and must return nil when they cannot inspect (no permission, nothing there).
public protocol TargetInspector: Sendable {
    func element(atScreenPoint x: Double, _ y: Double) -> InspectedElement?
    func focusedElement() -> InspectedElement?
}

/// Swift-side, independent validation of every proposal. The brain's risk and labels are advisory:
/// they can raise risk, never lower it. Confirmation decisions are enforced here, locally.
public struct ActionGate: Sendable {
    public static let allowedTypes: Set<String> = ["click", "double_click", "scroll", "type_text", "key_press", "move_pointer", "wait", "request_screenshot", "explain", "highlight"]
    public static let observeOnly: Set<String> = ["wait", "request_screenshot", "explain", "highlight"]
    static let pointerTypes: Set<String> = ["click", "double_click"]
    static let sensitivePattern = #"\b(send|delete|remove|erase|trash|pay|payment|purchase|buy|checkout|order|transfer|submit|sign ?in|log ?in|password|publish|post|share|confirm)\b"#
    private var seen = Set<String>()
    public init() {}

    /// - target: what Swift inspected itself. For click/double_click: the element at the point.
    ///   For type_text/key_press: the focused element. nil = could not be verified.
    public mutating func evaluate(_ p: ActionProposal, currentSession: String?, state: LocalSessionState, nowMs: Int64,
                                  target: InspectedElement? = nil) -> GateDecision {
        if seen.contains(p.actionID) { return .reject("duplicate action id") }
        seen.insert(p.actionID)
        guard state == .active else { return .reject("session is \(state.rawValue)") }
        guard p.sessionID == currentSession else { return .reject("proposal for another session") }
        guard nowMs < p.expiresAtMs else { return .reject("proposal expired") }
        guard Self.allowedTypes.contains(p.type) else { return .reject("action type not allowed") }
        if Self.observeOnly.contains(p.type) { return .allow }
        for k in ["x", "y", "dx", "dy"] { if let v = p.params[k], v.double == nil || !(v.double!.isFinite) { return .reject("invalid \(k)") } }
        if p.type == "type_text", target?.isSecureField == true { return .reject("typing into a password field is not allowed") }
        if Self.pointerTypes.contains(p.type) || p.type == "type_text", let t = target, !t.enabled { return .reject("target element is disabled") }

        var reasons = Self.classify(type: p.type, params: p.params, target: target)
        if p.brainRequiresConfirmation || p.brainRisk == .high { reasons.append("brain requested confirmation") }
        return reasons.isEmpty ? .allow : .needsConfirmation(reasons)
    }

    /// Reasons that require confirmation. Empty = no confirmation needed.
    public static func classify(type: String, params: JSONValue, target: InspectedElement?) -> [String] {
        var reasons: [String] = []
        let hint = params["target_label"]?.string
        func sensitive(_ s: String) -> Bool { s.range(of: sensitivePattern, options: [.regularExpression, .caseInsensitive]) != nil }

        if pointerTypes.contains(type) {
            guard let t = target else { return ["target element could not be verified"] }
            if sensitive(t.name) { reasons.append("element \"\(t.name)\" (\(t.role)) looks irreversible") }
            if let h = hint, !h.isEmpty {
                if sensitive(h) { reasons.append("brain hint \"\(h)\" looks irreversible") }  // an untrusted hint may only RAISE risk
                let a = h.lowercased(), b = t.name.lowercased()
                if !b.isEmpty && !a.contains(b) && !b.contains(a) { reasons.append("brain hint does not match the actual element") }
            }
        }
        if type == "type_text" {
            if target == nil { reasons.append("focused element could not be verified") }
            if let txt = params["text"]?.string, txt.contains("\n") || txt.contains("\r") { reasons.append("text contains a line break") }
        }
        if type == "key_press", let keys = params["keys"]?.array?.compactMap(\.string) {
            let k = Set(keys)
            let deletes: [Set<String>] = [["cmd", "backspace"], ["cmd", "delete"], ["cmd", "option", "backspace"]]
            if deletes.contains(where: { $0.isSubset(of: k) }) { reasons.append("key combination deletes") }
            if k.contains("cmd") && (k.contains("return") || k.contains("enter")) { reasons.append("cmd+return usually sends") }
            if k.contains("return") || k.contains("enter"), let t = target, sensitive(t.name) { reasons.append("Return on \"\(t.name)\"") }
        }
        return reasons
    }
}

/// Local safety authority. Every state change happens here first, synchronously, before anything is sent to the brain.
public final class SafetyController: @unchecked Sendable {
    private let lock = NSLock()
    private var _state: LocalSessionState = .idle
    private var killSwitch = KillSwitch()
    public private(set) var haltReason: String?
    public var onHalt: (@Sendable (String) -> Void)?

    public init() {}
    public var state: LocalSessionState { lock.withLock { _state } }

    public func activate() { lock.withLock { if _state != .halted { _state = .active } } }
    public func pause() { lock.withLock { if _state == .active { _state = .paused } } }
    public func resume() -> Bool { lock.withLock { guard _state == .paused else { return false }; _state = .active; return true } }

    /// Emergency stop. Local and immediate: no network round trip is involved.
    public func emergencyStop(_ reason: String) {
        let first: Bool = lock.withLock { let f = _state != .halted; _state = .halted; if f { haltReason = reason }; return f }
        if first { onHalt?(reason) }
    }
    public func escapePressed(at t: Double) {
        let hit = lock.withLock { killSwitch.escapePressed(at: t) }
        if hit { emergencyStop("Esc pressed twice") }
    }
    /// Brain unreachable: stop executing; the user decides whether to continue after reconnect.
    public func brainUnavailable() { lock.withLock { if _state == .active { _state = .paused } } }
    /// Explicit user action only (creating a new session). Clears a previous halt for the NEW session.
    public func beginNewSession() { lock.withLock { _state = .idle; haltReason = nil } }
    /// The session ended normally (user stop acknowledged, brain stopped it, session lost). Never clears a halt.
    public func sessionEnded() { lock.withLock { if _state != .halted { _state = .idle } } }
}
