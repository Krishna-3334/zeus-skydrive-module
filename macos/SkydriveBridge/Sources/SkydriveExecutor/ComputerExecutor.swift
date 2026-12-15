// Adapted from Freefall (https://github.com/walidboulanouar/freefall, MIT License, Copyright (c) 2026 Freefall contributors):
// app/Sources/FreefallClient/Executor.swift (AX-first click: walk up to 4 ancestors, focus text elements, AXPress
// button-like roles, else post events; AX text insertion via AXSelectedText then AXValue; event tagging),
// app/Sources/FreefallClient/AX.swift (element lookup), app/Sources/FreefallClient/InputTap.swift (tag check).
// See THIRD_PARTY_NOTICES.md. Freefall's command language, planner and modes are NOT ported.
//
// This executor has no safety logic of its own beyond hard refusals (secure fields, non-finite points).
// It must only be called by AppModel AFTER SkydriveSafety.ActionGate allowed the action, or the user confirmed it.
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Every event Skydrive posts carries this in `eventSourceUserData`, so the takeover monitor can tell
/// the agent's input from the user's.
public let skydriveEventTag: Int64 = 0x534B_4452_4956_4531 // "SKDRIVE1"

public enum ExecAction: Equatable, Sendable {
    case click(CGPoint), doubleClick(CGPoint), movePointer(CGPoint)
    case scroll(CGPoint, dx: Int32, dy: Int32)
    case typeText(String)
    case keyPress([String])
}

public struct ExecResult: Equatable, Sendable {
    public var ok: Bool
    /// ax-press, ax-focus, ax-insert, ax-value, events
    public var via: String
    public var error: String?
    public init(ok: Bool, via: String, error: String? = nil) { self.ok = ok; self.via = via; self.error = error }
}

/// Where OS events go. Real: CGEventPost to the HID stream. Tests: a recorder, so nothing reaches the OS.
public protocol EventPoster: AnyObject {
    func post(_ event: CGEvent)
}

public final class CGEventPoster: EventPoster {
    public init() {}
    public func post(_ event: CGEvent) { event.post(tap: .cghidEventTap) }
}

public final class RecordingPoster: EventPoster, @unchecked Sendable {
    public private(set) var events: [(type: CGEventType, location: CGPoint, tag: Int64, keyCode: Int64, flags: CGEventFlags)] = []
    public init() {}
    public func post(_ e: CGEvent) {
        events.append((e.type, e.location, e.getIntegerValueField(.eventSourceUserData), e.getIntegerValueField(.keyboardEventKeycode), e.flags))
    }
}

/// Minimal AX surface the executor needs; replaceable in tests.
public protocol AXActing {
    /// Try the accessibility route for a click at a global point. nil = not handled, fall back to events.
    func axClick(at p: CGPoint) -> String?
    /// Insert text into the focused element via AX. nil = not handled. Never called for secure fields.
    func axInsert(_ text: String) -> String?
    /// True when the focused element is a password field (the executor then refuses to type).
    func focusedIsSecure() -> Bool
}

public final class ComputerExecutor {
    public let poster: EventPoster
    public let ax: AXActing?
    public var preferAX = true

    public init(poster: EventPoster = CGEventPoster(), ax: AXActing? = SystemAX()) { self.poster = poster; self.ax = ax }

    public func execute(_ action: ExecAction) -> ExecResult {
        switch action {
        case .click(let p):
            guard p.x.isFinite, p.y.isFinite else { return .init(ok: false, via: "none", error: "invalid point") }
            if preferAX, let via = ax?.axClick(at: p) { return .init(ok: true, via: via) }
            mouse(.leftMouseDown, at: p, clicks: 1); mouse(.leftMouseUp, at: p, clicks: 1)
            return .init(ok: true, via: "events")
        case .doubleClick(let p):
            guard p.x.isFinite, p.y.isFinite else { return .init(ok: false, via: "none", error: "invalid point") }
            mouse(.leftMouseDown, at: p, clicks: 1); mouse(.leftMouseUp, at: p, clicks: 1)
            mouse(.leftMouseDown, at: p, clicks: 2); mouse(.leftMouseUp, at: p, clicks: 2)
            return .init(ok: true, via: "events")
        case .movePointer(let p):
            mouse(.mouseMoved, at: p, clicks: 0)
            return .init(ok: true, via: "events")
        case .scroll(let p, let dx, let dy):
            mouse(.mouseMoved, at: p, clicks: 0)
            guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
                return .init(ok: false, via: "none", error: "could not create scroll event")
            }
            e.location = p
            tagAndPost(e)
            return .init(ok: true, via: "events")
        case .typeText(let text):
            if ax?.focusedIsSecure() == true { return .init(ok: false, via: "none", error: "refused: password field") }
            if preferAX, let via = ax?.axInsert(text) { return .init(ok: true, via: via) }
            typeUnicode(text)
            return .init(ok: true, via: "events")
        case .keyPress(let keys):
            guard let (code, flags) = Self.chord(keys) else { return .init(ok: false, via: "none", error: "unknown key in \(keys)") }
            key(code, down: true, flags: flags); key(code, down: false, flags: flags)
            return .init(ok: true, via: "events")
        }
    }

    // MARK: events

    private func tagAndPost(_ e: CGEvent) {
        e.setIntegerValueField(.eventSourceUserData, value: skydriveEventTag)
        poster.post(e)
    }

    private func mouse(_ type: CGEventType, at p: CGPoint, clicks: Int64) {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
        if clicks > 0 { e.setIntegerValueField(.mouseEventClickState, value: clicks) }
        tagAndPost(e)
    }

    private func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        e.flags = flags
        tagAndPost(e)
    }

    /// Layout-independent typing: each chunk carries its own Unicode string.
    private func typeUnicode(_ text: String) {
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 16, units.count)])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                chunk.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                tagAndPost(e)
            }
            i += 16
        }
    }

    static let modifierFlags: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "alt": .maskAlternate, "option": .maskAlternate,
        "ctrl": .maskControl, "control": .maskControl, "fn": .maskSecondaryFn,
    ]
    static let namedKeys: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "escape": kVK_Escape, "esc": kVK_Escape,
        "backspace": kVK_Delete, "delete": kVK_ForwardDelete, "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow,
        "right": kVK_RightArrow, "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G,
        "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N,
        "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U,
        "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6,
        "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
    ]

    /// ["cmd","shift","t"] -> (keycode of t, cmd+shift). Exactly one non-modifier key.
    public static func chord(_ keys: [String]) -> (CGKeyCode, CGEventFlags)? {
        var flags: CGEventFlags = []
        var main: Int?
        for k in keys.map({ $0.lowercased() }) {
            if let f = modifierFlags[k] { flags.insert(f) }
            else if let c = namedKeys[k], main == nil { main = c }
            else { return nil }
        }
        guard let main else { return nil }
        return (CGKeyCode(main), flags)
    }
}

/// The real accessibility route (Freefall's AX-first algorithm). Requires the Accessibility permission;
/// without it every call returns nil/false and the executor falls back to events (which also need it).
public final class SystemAX: AXActing {
    public init() {}
    static let pressRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem", "AXPopUpButton",
                                          "AXLink", "AXDisclosureTriangle", "AXTab", "AXCell", "AXMenuButton"]
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    private func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    private func role(_ e: AXUIElement) -> String { attr(e, kAXRoleAttribute) as? String ?? "" }
    private func subrole(_ e: AXUIElement) -> String { attr(e, kAXSubroleAttribute) as? String ?? "" }
    private func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(e, &names) == .success ? (names as? [String] ?? []) : []
    }
    private func isSecure(_ e: AXUIElement) -> Bool { subrole(e) == "AXSecureTextField" || role(e) == "AXSecureTextField" }
    private func focused() -> AXUIElement? {
        guard let v = attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return nil }
        return (v as! AXUIElement) // CF type: the cast always succeeds for this attribute
    }

    public func axClick(at p: CGPoint) -> String? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success, var node = hit else { return nil }
        for _ in 0..<4 {
            let r = role(node)
            if Self.textRoles.contains(r) {
                return AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success ? "ax-focus" : nil
            }
            if Self.pressRoles.contains(r), actions(node).contains(kAXPressAction) {
                return AXUIElementPerformAction(node, kAXPressAction as CFString) == .success ? "ax-press" : nil
            }
            guard let parent = attr(node, kAXParentAttribute) else { break }
            node = parent as! AXUIElement
        }
        return nil
    }

    public func axInsert(_ text: String) -> String? {
        guard let f = focused(), !isSecure(f), Self.textRoles.contains(role(f)) else { return nil }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(f, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue,
           AXUIElementSetAttributeValue(f, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
            return "ax-insert"
        }
        return nil
    }

    public func focusedIsSecure() -> Bool { focused().map(isSecure) ?? false }
}
