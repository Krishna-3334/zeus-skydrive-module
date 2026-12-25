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

public enum SafetyMode: String, CaseIterable, Sendable, Identifiable {
    /// Routine UI interactions (opening/closing ordinary apps, browsing, clicking buttons/links, typing in ordinary
    /// fields, scrolling, copy/paste, window switching) run automatically without prompts. High-impact actions
    /// (sending, deleting, paying, security/privacy, installing, destructive commands) still require confirmation.
    case routineAutonomous
    /// Strict Accessibility verification: asks confirmation whenever a target element cannot be verified or labels differ.
    case strict

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .routineAutonomous: "Autonomous for routine tasks (Recommended)"
        case .strict: "Strict Accessibility verification"
        }
    }
}

public enum RiskLevel: String, Sendable, Comparable {
    case low, medium, high
    var rank: Int { switch self { case .low: 0; case .medium: 1; case .high: 2 } }
    public static func < (a: RiskLevel, b: RiskLevel) -> Bool { a.rank < b.rank }
}

/// An action proposal from the brain, parsed from `action.propose`.
public struct ActionProposal: Sendable, Equatable {
    public var actionID: String, sessionID: String, type: String
    public let instructionID: String?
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
        instructionID = e.data["instruction_id"]?.string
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
    public static let allowedTypes: Set<String> = [
        "click", "double_click", "right_click", "drag", "scroll", "type_text", "key_press", "move_pointer",
        "open_app", "close_app", "open_url", "wait", "request_screenshot", "explain", "highlight", "draw_circle", "draw_arrow", "clear_annotations",
    ]
    public static let observeOnly: Set<String> = [
        "wait", "request_screenshot", "explain", "highlight", "draw_circle", "draw_arrow", "clear_annotations",
    ]
    static let pointerTypes: Set<String> = ["click", "double_click", "right_click", "drag"]
    static let sensitivePattern = #"\b(send|reply|forward|delete|remove|erase|trash|empty ?trash|wipe|purge|destroy|format|pay|payment|purchase|buy|checkout|order|transfer|wire|withdraw|deposit|subscribe|donate|billing|submit|sign ?in|log ?in|sign ?out|password|passkey|2fa|two-factor|mfa|security|privacy|credentials|api ?key|publish|post|tweet|share|export|make ?public|invite|confirm|install|uninstall|revoke|deactivate)\b"#
    static let sensitiveAppPattern = #"\b(terminal|iterm|iterm2|script editor|system settings|system preferences|keychain access|disk utility|activity monitor|installer)\b"#
    static let protectedCloseAppPattern = #"\b(finder|zeus skydrive|skydrive|loginwindow|windowserver)\b"#
    static let secretFieldHintPattern = #"\b(password|passcode|pin|cvv|cvc|otp|one-time|secret|api ?key|card ?number|ssn)\b"#
    static let destructiveTextPattern = #"(\brm\s+-[a-z]*[rf]|^\s*sudo\s+|\bmkfs\b|\bdd\s+if=|\bcurl\b[^|\n]*\|\s*(?:sh|bash|zsh)|\bchmod\s+-R\s+777|\bkillall\b|\bosascript\s+-e)"#
    static let terminalBundles: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "org.alacritty",
        "io.alacritty", "dev.warp.warp-stable", "com.mitchellh.ghostty", "co.zeit.hyper",
    ]
    /// Plain editors where Return in a text area only starts a new line.
    static let editorBundles: Set<String> = ["com.apple.textedit", "com.apple.notes"]
    static let searchFieldPattern = #"\b(search|url|address bar|find)\b"#
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let maxAutomaticQuery = 200
    public var mode: SafetyMode
    public var axTrusted: Bool
    /// Skydrive never clicks or types in its own windows: that could press its own Allow button or change its settings.
    public var ownPID: Int32 = ProcessInfo.processInfo.processIdentifier
    private var seen = Set<String>()
    public init(mode: SafetyMode = .routineAutonomous, axTrusted: Bool = true) { self.mode = mode; self.axTrusted = axTrusted }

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
        for k in ["x", "y", "dx", "dy", "from_x", "from_y"] { if let v = p.params[k], v.double == nil || !(v.double!.isFinite) { return .reject("invalid \(k)") } }
        if Self.pointerTypes.contains(p.type) || p.type == "type_text" || p.type == "key_press", let t = target, t.pid == ownPID {
            return .reject("Skydrive never operates its own windows")
        }
        if p.type == "type_text" {
            if target?.isSecureField == true { return .reject("typing into a password field is not allowed") }
            if target == nil, let hint = p.params["target_label"]?.string,
               hint.range(of: Self.secretFieldHintPattern, options: [.regularExpression, .caseInsensitive]) != nil {
                return .reject("typing into a password or secret field is not allowed")
            }
        }
        if Self.pointerTypes.contains(p.type) || p.type == "type_text", let t = target, !t.enabled { return .reject("target element is disabled") }

        if p.type == "open_url" {
            guard let raw = p.params["url"]?.string,
                  let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else {
                return .reject("only http/https URLs are allowed")
            }
        }
        var reasons = Self.classify(type: p.type, params: p.params, target: target, mode: mode, axTrusted: axTrusted)
        if p.brainRequiresConfirmation || p.brainRisk == .high { reasons.append("brain requested confirmation") }
        return reasons.isEmpty ? .allow : .needsConfirmation(reasons)
    }

    /// Reasons that require confirmation. Empty = no confirmation needed.
    public static func classify(type: String, params: JSONValue, target: InspectedElement?, mode: SafetyMode = .routineAutonomous, axTrusted: Bool = true) -> [String] {
        var reasons: [String] = []
        let hint = params["target_label"]?.string
        func sensitive(_ s: String) -> Bool { s.range(of: sensitivePattern, options: [.regularExpression, .caseInsensitive]) != nil }
        func destructive(_ s: String) -> Bool { s.range(of: destructiveTextPattern, options: [.regularExpression, .caseInsensitive]) != nil }

        if pointerTypes.contains(type) {
            if let t = target {
                if sensitive(t.name) { reasons.append("element \"\(t.name)\" (\(t.role)) looks high-impact") }
                if let h = hint, !h.isEmpty {
                    if sensitive(h) { reasons.append("brain hint \"\(h)\" looks high-impact") } // an untrusted hint may only RAISE risk
                    if mode == .strict {
                        let a = h.lowercased(), b = t.name.lowercased()
                        if !b.isEmpty && !a.contains(b) && !b.contains(a) { reasons.append("brain hint does not match the actual element") }
                    }
                }
            } else {
                if mode == .strict { return ["target element could not be verified"] }
                if let h = hint, !h.isEmpty, sensitive(h) {
                    reasons.append("target \"\(h)\" looks high-impact")
                }
            }
            if (target?.name ?? "").isEmpty && (hint ?? "").isEmpty { reasons.append("nothing identifies what this would click") }
        }
        if type == "open_app" {
            let app = params["app"]?.string ?? ""
            if app.isEmpty || app.contains("/") || app.contains("..") { return ["invalid application name"] }
            if app.range(of: sensitiveAppPattern, options: [.regularExpression, .caseInsensitive]) != nil {
                reasons.append("opening \"\(app)\" can run system or shell actions")
            }
        }
        if type == "close_app" {
            let app = params["app"]?.string ?? ""
            if app.isEmpty || app.contains("/") || app.contains("..") { return ["invalid application name"] }
            if app.range(of: protectedCloseAppPattern, options: [.regularExpression, .caseInsensitive]) != nil
                || app.range(of: sensitiveAppPattern, options: [.regularExpression, .caseInsensitive]) != nil {
                reasons.append("closing \"\(app)\" requires confirmation")
            }
        }
        if type == "open_url" {
            let app = params["app"]?.string ?? ""
            if app.contains("/") || app.contains("..") { return ["invalid browser name"] }
            if let u = params["url"]?.string.flatMap(URLComponents.init(string:)) {
                if u.user != nil || u.password != nil { reasons.append("the address contains sign-in details") }
                if (u.percentEncodedQuery ?? "").count + (u.percentEncodedFragment ?? "").count > maxAutomaticQuery {
                    reasons.append("the address carries a lot of data to the website")
                }
            }
        }
        if type == "type_text" {
            if mode == .strict && target == nil { reasons.append("focused element could not be verified") }
            else if !axTrusted && target == nil { reasons.append("Accessibility permission is needed to check for password fields") }
            if let t = target, sensitive(t.name) { reasons.append("focused field \"\(t.name)\" looks high-impact") }
            if let h = hint, !h.isEmpty, sensitive(h) { reasons.append("target \"\(h)\" looks high-impact") }
            if let txt = params["text"]?.string {
                if destructive(txt) { reasons.append("text looks like a potentially destructive command") }
                if txt.contains("\n") || txt.contains("\r") {
                    if mode == .strict || target.map({ sensitive($0.name) }) == true {
                        reasons.append("text contains a line break")
                    }
                    if let why = commitReason(target) { reasons.append("a line break " + why) }
                }
            }
        }
        if type == "key_press", let keys = params["keys"]?.array?.compactMap(\.string) {
            let aliases = ["command": "cmd", "option": "alt", "control": "ctrl", "enter": "return"] // same names the executor accepts
            let k = Set(keys.map { $0.lowercased() }.map { aliases[$0] ?? $0 })
            let bundle = target?.bundleID?.lowercased()
            if k.contains("backspace") || k.contains("delete") {
                if k.contains("cmd") { reasons.append("key combination deletes") }
                else if !(target.map { textRoles.contains($0.role) } ?? false) { reasons.append("may delete the selected item") }
            }
            if k.isSuperset(of: ["cmd", "shift", "d"]), bundle == nil || bundle == "com.apple.mail" { reasons.append("cmd+shift+d sends in Mail") }
            if k.isSuperset(of: ["cmd", "shift", "q"]) { reasons.append("logs you out") }
            if k.isSuperset(of: ["cmd", "v"]), let b = bundle, terminalBundles.contains(b) { reasons.append("pasting into a terminal can run commands") }
            if k.contains("space"), let t = target, !textRoles.contains(t.role), sensitive(t.name) { reasons.append("Space on \"\(t.name)\"") }
            if k.contains("cmd") && k.contains("return") { reasons.append("cmd+return usually sends") }
            if k.contains("return") {
                if let t = target, sensitive(t.name) { reasons.append("Return on \"\(t.name)\"") }
                else if let h = hint, !h.isEmpty, sensitive(h) { reasons.append("Return on \"\(h)\"") }
                if let why = commitReason(target) { reasons.append("Return " + why) }
            }
        }
        return reasons
    }

    /// Why Return (or a typed line break) needs approval here. nil = it only searches or starts a new line.
    /// Uses only what Swift read itself; the brain's label can never make Return automatic.
    static func commitReason(_ target: InspectedElement?) -> String? {
        guard let t = target else { return "may send or submit, and the focused field could not be verified" }
        let bundle = t.bundleID?.lowercased() ?? ""
        if terminalBundles.contains(bundle) { return "runs a command in a terminal" }
        if t.role == "AXSearchField" || t.subrole == "AXSearchField" { return nil }
        if textRoles.contains(t.role), t.name.range(of: searchFieldPattern, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        if t.role == "AXTextArea", editorBundles.contains(bundle) { return nil }
        return "may send or submit"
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
