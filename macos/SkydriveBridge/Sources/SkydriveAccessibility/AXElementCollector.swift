// Adapted from Freefall's app/Sources/FreefallClient/Elements.swift and AX.swift
// (https://github.com/walidboulanouar/freefall, MIT License, Copyright (c) 2026 Freefall contributors; see
// THIRD_PARTY_NOTICES.md). Walks the frontmost app's Accessibility tree (never prompting, never reading text field values,
// never descending into secure password fields) so the vision planner receives clickable UI bounds alongside frames.
import AppKit
import ApplicationServices
import Foundation

public struct AXCollectedElement: Sendable, Equatable {
    public var id: Int
    public var role: String
    public var label: String
    public var globalFrame: CGRect

    public init(id: Int, role: String, label: String, globalFrame: CGRect) {
        self.id = id; self.role = role; self.label = label; self.globalFrame = globalFrame
    }
}

public enum AXElementCollector {
    static let actionableRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem",
        "AXPopUpButton", "AXLink", "AXDisclosureTriangle", "AXTab", "AXMenuButton",
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXCell",
    ]
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    public static func collectFrontmost(limit: Int = 60, maxNodes: Int = 700, maxSeconds: Double = 1.5, ownPID: pid_t = ProcessInfo.processInfo.processIdentifier) -> (appName: String, elements: [AXCollectedElement]) {
        guard AXIsProcessTrusted() else { return ("", []) }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ownPID else { return ("", []) }
        let appName = app.localizedName ?? app.bundleIdentifier ?? ""
        return (appName, collect(pid: app.processIdentifier, limit: limit, maxNodes: maxNodes, maxSeconds: maxSeconds))
    }

    /// Bounded in time as well as size: an app that answers slowly must not hold up knowing which app is in front.
    static func collect(pid: pid_t, limit: Int = 60, maxNodes: Int = 700, maxSeconds: Double = 1.5) -> [AXCollectedElement] {
        let end = ProcessInfo.processInfo.systemUptime + maxSeconds
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.5) // the default is 6 s per question
        var queue: [AXUIElement] = []
        if let focusedWin = attr(root, kAXFocusedWindowAttribute) {
            queue.append(focusedWin as! AXUIElement)
        } else if let windows = attr(root, kAXWindowsAttribute) as? [AXUIElement], let first = windows.first {
            queue.append(first)
        } else {
            queue.append(root)
        }

        var out: [AXCollectedElement] = []
        var inPlayerPage = Set<Int>()
        var timeline: AXCollectedElement?
        var visited = 0
        var idx = 0
        while idx < queue.count, visited < maxNodes, (out.count < limit || (!inPlayerPage.isEmpty && timeline == nil)), ProcessInfo.processInfo.systemUptime < end {
            let el = queue[idx]; idx += 1; visited += 1
            AXUIElementSetMessagingTimeout(el, 0.5)
            let role = (attr(el, kAXRoleAttribute) as? String) ?? ""
            let subrole = (attr(el, kAXSubroleAttribute) as? String) ?? ""
            // Privacy: never inspect or descend into password fields.
            if role == "AXSecureTextField" || subrole == "AXSecureTextField" { continue }

            let enabled = (attr(el, kAXEnabledAttribute) as? Bool) ?? true
            // Only read numeric playback data inside a YouTube watch page.
            // Never include the page URL or title in the timeline metadata.
            var youtube = inPlayerPage.contains(idx - 1)
            if role == "AXWebArea" {
                let url = attr(el, kAXURLAttribute) as? URL
                youtube = ["youtube.com", "www.youtube.com", "m.youtube.com"].contains(url?.host?.lowercased() ?? "") && url?.path == "/watch"
            }
            if youtube, enabled, role == "AXSlider", let rect = frame(of: el),
               rect.width >= 160, rect.height > 0, rect.height <= 60,
               ["seek slider", "seek", "video progress"].contains(bestLabel(of: el, role: role).lowercased()),
               let total = attr(el, kAXMaxValueAttribute) as? NSNumber,
               let current = attr(el, kAXValueAttribute) as? NSNumber,
               total.doubleValue.isFinite, total.doubleValue > 0,
               current.doubleValue >= 0, current.doubleValue <= total.doubleValue {
                timeline = AXCollectedElement(id: limit, role: role,
                    label: "YouTube seek: \(current.doubleValue)/\(total.doubleValue)", globalFrame: rect)
            }
            if out.count < limit, enabled, actionableRoles.contains(role), let rect = frame(of: el), rect.width >= 4, rect.height >= 4 {
                let label = bestLabel(of: el, role: role)
                if !label.isEmpty || textRoles.contains(role) {
                    out.append(AXCollectedElement(id: out.count + 1, role: role, label: label, globalFrame: rect))
                }
            }
            if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
                for c in children.prefix(64) {
                    if queue.count >= maxNodes { break }
                    if youtube { inPlayerPage.insert(queue.count) }
                    queue.append(c)
                }
            }
        }
        if let timeline, limit > 0 {
            if out.count == limit { out.removeLast() }
            out.insert(timeline, at: 0)
        }
        return out
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private static func bestLabel(of el: AXUIElement, role: String) -> String {
        // Never read kAXValueAttribute (could hold sensitive user input). Read only title, description, placeholder, identifier.
        let candidates = [
            attr(el, kAXTitleAttribute) as? String,
            attr(el, kAXDescriptionAttribute) as? String,
            attr(el, kAXPlaceholderValueAttribute) as? String,
            attr(el, kAXIdentifierAttribute) as? String,
        ]
        for c in candidates {
            if let t = c?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                return String(t.prefix(120))
            }
        }
        return textRoles.contains(role) ? "input" : ""
    }

    private static func frame(of el: AXUIElement) -> CGRect? {
        guard let posVal = attr(el, kAXPositionAttribute), let sizeVal = attr(el, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero
        var s = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &p),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &s) else { return nil }
        guard p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite else { return nil }
        return CGRect(origin: p, size: s)
    }
}

