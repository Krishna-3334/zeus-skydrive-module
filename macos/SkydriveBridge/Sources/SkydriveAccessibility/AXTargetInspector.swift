import Foundation
import ApplicationServices
import AppKit
import SkydriveSafety

/// Reads the real element under a screen point (or the focused element) through the Accessibility API.
/// - Never prompts for permission: if the process is not trusted it returns nil, and the gate then
///   requires confirmation ("could not be verified").
/// - Reads role, subrole, title, description and enabled. It NEVER reads AXValue, so secure-field
///   contents can't be read.
/// - Coordinates are global screen points (top-left origin). Mapping from frame pixels is the caller's job.
public struct AXTargetInspector: TargetInspector {
    public init() {}

    public static var isTrusted: Bool { AXIsProcessTrusted() }  // no prompt

    public func element(atScreenPoint x: Double, _ y: Double) -> InspectedElement? {
        guard Self.isTrusted else { return nil }
        let system = AXUIElementCreateSystemWide()
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(x), Float(y), &el) == .success, let el else { return nil }
        return Self.describe(Self.actionable(el))
    }

    public func focusedElement() -> InspectedElement? {
        guard Self.isTrusted else { return nil }
        let system = AXUIElementCreateSystemWide()
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return Self.describe(ref as! AXUIElement)
    }

    /// A point usually hits the text or icon INSIDE a button. The executor presses the enclosing control (up to 4 levels,
    /// see SystemAX.axClick), so the gate must judge that same control, not its unnamed child.
    static func actionable(_ el: AXUIElement) -> AXUIElement {
        var node = el
        for _ in 0..<4 {
            var pid: pid_t = 0
            AXUIElementGetPid(node, &pid)
            if pid == ProcessInfo.processInfo.processIdentifier { return el } // own window: refused by the gate anyway
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &v) == .success, let r = v as? String,
               actionableRoles.contains(r) { return node }
            guard AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &v) == .success,
                  let p = v, CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            node = p as! AXUIElement
        }
        return el
    }
    static let actionableRoles: Set<String> = AXElementCollector.actionableRoles.subtracting(["AXCell"])

    static func describe(_ el: AXUIElement) -> InspectedElement? {
        // Our own window: only the owner matters (the gate refuses it), and querying it off the main thread is unsafe.
        var owner: pid_t = 0
        AXUIElementGetPid(el, &owner)
        if owner == ProcessInfo.processInfo.processIdentifier { return InspectedElement(role: "AXOwnWindow", pid: owner) }
        func str(_ attr: String) -> String? {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
            return v as? String
        }
        guard let role = str(kAXRoleAttribute) else { return nil }
        var enabledRef: CFTypeRef?
        let enabled = AXUIElementCopyAttributeValue(el, kAXEnabledAttribute as CFString, &enabledRef) == .success ? ((enabledRef as? Bool) ?? true) : true
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return InspectedElement(role: role, subrole: str(kAXSubroleAttribute), title: str(kAXTitleAttribute),
                                label: str(kAXDescriptionAttribute), enabled: enabled, pid: pid,
                                bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    }
}
