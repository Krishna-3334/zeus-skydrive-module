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
    case click(CGPoint), doubleClick(CGPoint), rightClick(CGPoint), drag(from: CGPoint, to: CGPoint), movePointer(CGPoint)
    case scroll(CGPoint, dx: Int32, dy: Int32)
    case typeText(String)
    case keyPress([String])
    case openApp(String)
    case closeApp(String)
    case openURL(URL, app: String?)
}

public protocol AppOpening: Sendable {
    func openApp(named name: String) -> ExecResult
    func closeApp(named name: String) -> ExecResult
    func openURL(_ url: URL, inApp appName: String?) -> ExecResult
}

public struct WorkspaceAppOpener: AppOpening {
    public init() {}
    private func findAppURL(named name: String) -> URL? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("..") else { return nil }
        let fm = FileManager.default
        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            NSHomeDirectory() + "/Applications",
        ]
        for dir in searchDirs {
            let direct = URL(fileURLWithPath: dir).appendingPathComponent("\(trimmed).app")
            if fm.fileExists(atPath: direct.path) { return direct }
            if let items = try? fm.contentsOfDirectory(atPath: dir) {
                if let match = items.first(where: { $0.lowercased() == "\(trimmed.lowercased()).app" }) {
                    return URL(fileURLWithPath: dir).appendingPathComponent(match)
                }
            }
        }
        if let running = NSWorkspace.shared.runningApplications.first(where: { ($0.localizedName ?? "").caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return running.bundleURL
        }
        return nil
    }
    public func openApp(named name: String) -> ExecResult {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("..") else {
            return .init(ok: false, via: "none", error: "invalid app name")
        }
        if let url = findAppURL(named: trimmed) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            let sem = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable { var error: Error? }
            let box = Box()
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
                box.error = err
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 3.0)
            if let err = box.error { return .init(ok: false, via: "none", error: err.localizedDescription) }
            return .init(ok: true, via: "workspace-open")
        }
        if let running = NSWorkspace.shared.runningApplications.first(where: { ($0.localizedName ?? "").caseInsensitiveCompare(trimmed) == .orderedSame }) {
            let ok = running.activate()
            return ok ? .init(ok: true, via: "workspace-activate") : .init(ok: false, via: "none", error: "could not activate \(trimmed)")
        }
        return .init(ok: false, via: "none", error: "application \"\(trimmed)\" not found")
    }

    public func closeApp(named name: String) -> ExecResult {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("..") else {
            return .init(ok: false, via: "none", error: "invalid app name")
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.processIdentifier != ownPID &&
            ($0.localizedName ?? "").caseInsensitiveCompare(trimmed) == .orderedSame
        }) else {
            return .init(ok: false, via: "none", error: "application \"\(trimmed)\" is not running")
        }
        guard running.bundleIdentifier != "com.apple.finder" else {
            return .init(ok: false, via: "none", error: "refused to quit Finder")
        }
        let ok = running.terminate()
        return ok ? .init(ok: true, via: "workspace-terminate") : .init(ok: false, via: "none", error: "could not quit \(trimmed)")
    }

    public func openURL(_ url: URL, inApp appName: String?) -> ExecResult {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .init(ok: false, via: "none", error: "only http/https URLs are allowed")
        }
        if let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let appURL = findAppURL(named: appName) else {
                return .init(ok: false, via: "none", error: "browser \"\(appName)\" not found")
            }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            let sem = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable { var error: Error? }
            let box = Box()
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg) { _, err in
                box.error = err
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 3.0)
            if let err = box.error { return .init(ok: false, via: "none", error: err.localizedDescription) }
            return .init(ok: true, via: "workspace-open-url")
        }
        let ok = NSWorkspace.shared.open(url)
        return ok ? .init(ok: true, via: "workspace-open-url") : .init(ok: false, via: "none", error: "could not open \(url.absoluteString)")
    }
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
    public let opener: AppOpening
    public var preferAX = true

    public init(poster: EventPoster = CGEventPoster(), ax: AXActing? = SystemAX(), opener: AppOpening = WorkspaceAppOpener()) {
        self.poster = poster; self.ax = ax; self.opener = opener
    }

    public func execute(_ action: ExecAction) -> ExecResult {
        switch action {
        case .click(let p):
            guard p.x.isFinite, p.y.isFinite else { return .init(ok: false, via: "none", error: "invalid point") }
            if preferAX, let via = ax?.axClick(at: p) { return .init(ok: true, via: via) }
            if let err = ensureEventPermission() { return err }
            prepareLiveClick(at: p)
            mouse(.leftMouseDown, at: p, clicks: 1)
            settleLiveEvent()
            mouse(.leftMouseUp, at: p, clicks: 1)
            return .init(ok: true, via: "events")
        case .doubleClick(let p):
            guard p.x.isFinite, p.y.isFinite else { return .init(ok: false, via: "none", error: "invalid point") }
            if let err = ensureEventPermission() { return err }
            prepareLiveClick(at: p)
            mouse(.leftMouseDown, at: p, clicks: 1); mouse(.leftMouseUp, at: p, clicks: 1)
            settleLiveEvent()
            mouse(.leftMouseDown, at: p, clicks: 2); mouse(.leftMouseUp, at: p, clicks: 2)
            return .init(ok: true, via: "events")
        case .rightClick(let p):
            guard p.x.isFinite, p.y.isFinite else { return .init(ok: false, via: "none", error: "invalid point") }
            if let err = ensureEventPermission() { return err }
            prepareLiveClick(at: p)
            mouse(.rightMouseDown, at: p, clicks: 1, button: .right)
            settleLiveEvent()
            mouse(.rightMouseUp, at: p, clicks: 1, button: .right)
            return .init(ok: true, via: "events")
        case .drag(let from, let to):
            guard from.x.isFinite, from.y.isFinite, to.x.isFinite, to.y.isFinite else {
                return .init(ok: false, via: "none", error: "invalid drag points")
            }
            if let err = ensureEventPermission() { return err }
            mouse(.mouseMoved, at: from, clicks: 0)
            mouse(.leftMouseDown, at: from, clicks: 1)
            let steps = 8
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let pt = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                mouse(.leftMouseDragged, at: pt, clicks: 1)
            }
            mouse(.leftMouseUp, at: to, clicks: 1)
            return .init(ok: true, via: "events")
        case .movePointer(let p):
            if let err = ensureEventPermission() { return err }
            mouse(.mouseMoved, at: p, clicks: 0)
            return .init(ok: true, via: "events")
        case .scroll(let p, let dx, let dy):
            if let err = ensureEventPermission() { return err }
            mouse(.mouseMoved, at: p, clicks: 0)
            // Zeus uses positive page offsets for down. Quartz uses positive wheel motion for up.
            let verticalWheel = Int32(clamping: -Int64(dy))
            guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: verticalWheel, wheel2: dx, wheel3: 0) else {
                return .init(ok: false, via: "none", error: "could not create scroll event")
            }
            e.location = p
            tagAndPost(e)
            return .init(ok: true, via: "events")
        case .typeText(let text):
            if ax?.focusedIsSecure() == true { return .init(ok: false, via: "none", error: "refused: password field") }
            if let system = ax as? SystemAX, let field = system.chromeAddressField() {
                if let err = ensureEventPermission() { return err }
                guard !text.isEmpty, !text.contains(where: { $0.isNewline || $0 == "\t" }),
                      let prefix = system.addressPrefix(field) else {
                    return .init(ok: false, via: "events", error: "Cannot verify Chrome address selection")
                }
                for character in text {
                    guard let current = system.chromeAddressField(), CFEqual(current, field) else {
                        return .init(ok: false, via: "events", error: "Chrome address bar lost focus")
                    }
                    if let (code, flags) = Self.addressKey(character) {
                        key(code, down: true, flags: flags)
                        settleLiveEvent()
                        key(code, down: false, flags: flags)
                    } else {
                        typeUnicode(String(character))
                    }
                    settleLiveEvent()
                }
                let expected = prefix + text
                for _ in 0..<12 {
                    guard let current = system.chromeAddressField(), CFEqual(current, field) else { break }
                    if system.addressValue(field)?.hasPrefix(expected) == true {
                        return .init(ok: true, via: "chrome-keys")
                    }
                    usleep(20_000)
                }
                return .init(ok: false, via: "chrome-keys", error: "Chrome did not confirm the typed address. Check the field before continuing.")
            }
            if preferAX, let via = ax?.axInsert(text) { return .init(ok: true, via: via) }
            if let err = ensureEventPermission() { return err }
            typeUnicode(text)
            return .init(ok: true, via: "events")
        case .keyPress(let keys):
            guard let (code, flags) = Self.chord(keys) else { return .init(ok: false, via: "none", error: "unknown key in \(keys)") }
            if let err = ensureEventPermission() { return err }
            key(code, down: true, flags: flags)
            settleLiveEvent()
            key(code, down: false, flags: flags)
            return .init(ok: true, via: "events")
        case .openApp(let app):
            return opener.openApp(named: app)
        case .closeApp(let app):
            return opener.closeApp(named: app)
        case .openURL(let url, let app):
            return opener.openURL(url, inApp: app)
        }
    }

    private func ensureEventPermission() -> ExecResult? {
        guard poster is CGEventPoster else { return nil }
        guard AXIsProcessTrusted() else {
            return .init(ok: false, via: "none", error: "Accessibility permission is off for Zeus Skydrive. Enable it in System Settings › Privacy & Security › Accessibility.")
        }
        return nil
    }

    private func prepareLiveClick(at p: CGPoint) {
        guard poster is CGEventPoster else { return }
        if AXIsProcessTrusted() {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success, let hit {
                var pid: pid_t = 0
                AXUIElementGetPid(hit, &pid)
                if pid != 0, pid != ProcessInfo.processInfo.processIdentifier,
                   let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
                    app.activate()
                    usleep(40_000)
                }
            }
        }
        mouse(.mouseMoved, at: p, clicks: 0)
        usleep(12_000)
    }

    private func settleLiveEvent() {
        if poster is CGEventPoster { usleep(12_000) }
    }

    // MARK: events

    private func tagAndPost(_ e: CGEvent) {
        e.setIntegerValueField(.eventSourceUserData, value: skydriveEventTag)
        poster.post(e)
    }

    private func mouse(_ type: CGEventType, at p: CGPoint, clicks: Int64, button: CGMouseButton = .left) {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        if clicks > 0 { e.setIntegerValueField(.mouseEventClickState, value: clicks) }
        tagAndPost(e)
    }

    private func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        e.flags = flags
        tagAndPost(e)
    }

    /// Layout-independent typing: each chunk carries its own Unicode string, never splitting a UTF-16 surrogate pair.
    private func typeUnicode(_ text: String) {
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            var end = min(i + 16, units.count)
            if end < units.count, end > i + 1, UTF16.isLeadSurrogate(units[end - 1]) {
                end -= 1
            }
            let chunk = Array(units[i..<end])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                chunk.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                tagAndPost(e)
            }
            i = end
        }
    }

    static func addressKey(_ c: Character) -> (CGKeyCode, CGEventFlags)? {
        let shifted = Dictionary(uniqueKeysWithValues: zip("~!@#$%^&*()_+{}|:\"<>?", "`1234567890-=[]\\;',./"))
        if let key = shifted[c] { return chord(["shift", String(key)]) }
        if c == " " { return chord(["space"]) }
        guard c.isASCII else { return nil }
        return chord(c.isUppercase ? ["shift", c.lowercased()] : [String(c)])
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
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave, "\\": kVK_ANSI_Backslash,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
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
    /// macOS turns this on while a password field has the keyboard. It works even when an app hides its controls.
    private let secureInput: () -> Bool
    private let readFocus: (() -> AXUIElement?)?
    public init(secureInput: @escaping () -> Bool = { IsSecureEventInputEnabled() }, readFocus: (() -> AXUIElement?)? = nil) {
        self.secureInput = secureInput; self.readFocus = readFocus
    }
    static let pressRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem", "AXPopUpButton",
                                          "AXDisclosureTriangle", "AXTab", "AXMenuButton"]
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
        if let readFocus { return readFocus() }
        guard let v = attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return nil }
        return (v as! AXUIElement) // CF type: the cast always succeeds for this attribute
    }

    public func axClick(at p: CGPoint) -> String? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success, let first = hit else { return nil }
        // Web content (Chrome, Safari, Electron): AXPress on web elements often no-ops; use real mouse clicks instead.
        var probe: AXUIElement? = first
        for _ in 0..<10 {
            guard let el = probe else { break }
            if role(el) == "AXWebArea" { return nil }
            probe = attr(el, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        var node = first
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

    // Chrome may display AXSelectedText without updating its navigation model.
    func addressValue(_ field: AXUIElement) -> String? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &value)
        return value as? String
    }

    func addressPrefix(_ field: AXUIElement) -> String? {
        guard let text = addressValue(field), !text.isEmpty else { return "" }
        var selection: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, &selection) == .success,
              let selection, CFGetTypeID(selection) == AXValueGetTypeID(),
              AXValueGetValue(selection as! AXValue, .cfRange, &range),
              (0...text.utf16.count).contains(range.location) else { return nil }
        return (text as NSString).substring(to: range.location)
    }

    func chromeAddressField() -> AXUIElement? {
        guard let f = focused(), role(f) == "AXTextField", !isSecure(f) else { return nil }
        var pid: pid_t = 0
        var description: CFTypeRef?
        guard AXUIElementGetPid(f, &pid) == .success,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.google.Chrome",
              AXUIElementCopyAttributeValue(f, kAXDescriptionAttribute as CFString, &description) == .success,
              description as? String == "Address and search bar" else { return nil }
        return f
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

    /// When the focused element can't be read, macOS's own secure-input state decides.
    public func focusedIsSecure() -> Bool { focused().map(isSecure) ?? secureInput() }
}
