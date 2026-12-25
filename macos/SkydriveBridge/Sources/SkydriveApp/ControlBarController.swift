import AppKit
import SwiftUI
import Observation
import SkydriveAppCore

/// Shared between the control bar, the menu and Settings.
@MainActor @Observable
final class BarState {
    var visible = false
    /// Incremented to ask the bar to focus its text field.
    var focusRequests = 0
    /// Text mode: the composer is shown under the status pill. Clicking the blossom toggles it.
    var composerOpen = true
}

enum BarAnchor: String, CaseIterable, Identifiable {
    case left, center, right
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

@MainActor
final class ControlBarController {
    static let width: CGFloat = 440
    private let panel = ControlBarPanel(width: ControlBarController.width)
    private let stopSession: () -> Void
    private let state: BarState
    private var contentHeight: CGFloat = 80
    private var snapping = false
    private var observers: [NSObjectProtocol] = []

    init(model: AppModel, state: BarState, voice: VoiceInput, stopSession: @escaping () -> Void, openSettings: @escaping () -> Void) {
        self.state = state
        self.stopSession = stopSession
        let root = ControlBarView(model: model, state: state, voice: voice, openSettings: openSettings,
                                  onStop: stopSession, onMinimize: { [weak self] in self?.hide() },
                                  onHeight: { [weak self] h in self?.setHeight(h) })
        // Typed or spoken: whichever way a request was sent, or approved, the keyboard goes back first.
        model.onYieldKeyboard = { [weak self] in self?.yieldFocus() }
        model.barClearance.move = { [weak self] points in self?.moveAside(from: points) ?? false }
        let host = NSHostingView(rootView: root)
        host.sizingOptions = [] // the controller sizes the panel; SwiftUI reports its height
        panel.title = "Zeus Composer"
        panel.setAccessibilityLabel("Zeus Composer")
        panel.contentView = host
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        })
        observers.append(nc.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didMove() }
        })
    }

    var anchor: BarAnchor {
        get { BarAnchor(rawValue: UserDefaults.standard.string(forKey: Prefs.barPosition) ?? "") ?? .center }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Prefs.barPosition) }
    }

    func show() {
        reposition(on: screenUnderPointer())
        panel.orderFrontRegardless()
        state.visible = true
    }

    func hide() {
        stopSession()
        yieldFocus()
        panel.orderOut(nil)
        state.visible = false
    }

    func toggle() {
        if panel.isVisible { hide() } else { show(); focus() }
    }

    func focus() {
        panel.makeKey()
        state.focusRequests += 1
    }

    /// Returns the keyboard to the app in front, so keys and typing reach that app.
    func yieldFocus() { panel.releaseKeyboard() }

    /// Top edge of the visible frame (below the menu bar), at the chosen anchor.
    func reposition(on screen: NSScreen? = nil) {
        guard let screen = screen ?? panel.screen ?? NSScreen.main else { return }
        place(at: anchor, in: screen.visibleFrame)
    }

    private static func x(of anchor: BarAnchor, in vf: NSRect) -> CGFloat {
        switch anchor {
        case .left: vf.minX + 8
        case .center: vf.midX - width / 2
        case .right: vf.maxX - width - 8
        }
    }

    private func place(at anchor: BarAnchor, in vf: NSRect) {
        let x = Self.x(of: anchor, in: vf)
        snapping = true
        panel.setFrame(NSRect(x: x, y: vf.maxY - contentHeight, width: Self.width, height: contentHeight), display: true)
        snapping = false
    }

    /// Where the bar should go so it covers none of `points` (Cocoa coordinates). nil = it is clear already, or no place is.
    /// Judges the whole column, because the bar grows downward. Prefers right: page content usually starts at the left.
    static func clearAnchor(bar: NSRect, points: [NSPoint], in vf: NSRect) -> BarAnchor? {
        let margin: CGFloat = 12
        guard points.contains(where: { bar.insetBy(dx: -margin, dy: -margin).contains($0) }) else { return nil }
        return [BarAnchor.right, .left, .center].first { a in
            let left = x(of: a, in: vf)
            return !points.contains { $0.x >= left - margin && $0.x <= left + width + margin }
        }
    }

    /// Steps aside for one action. The user's chosen position is kept and used the next time the bar is shown.
    private func moveAside(from points: [CGPoint]) -> Bool {
        guard panel.isVisible, let screen = panel.screen, let primary = NSScreen.screens.first else { return false }
        let cocoa = points.map { NSPoint(x: $0.x, y: primary.frame.maxY - $0.y) } // global points have a top-left origin
        guard let free = Self.clearAnchor(bar: panel.frame, points: cocoa, in: screen.visibleFrame) else { return false }
        place(at: free, in: screen.visibleFrame)
        return true
    }

    /// Keeps the top edge fixed while the content grows or shrinks.
    private func setHeight(_ h: CGFloat) {
        let h = max(60, ceil(h))
        guard abs(h - contentHeight) > 0.5 else { return }
        contentHeight = h
        var f = panel.frame
        let top = f.maxY
        f.size.height = h; f.origin.y = top - h
        snapping = true
        panel.setFrame(f, display: true)
        snapping = false
    }

    /// After the user drags the bar, snap it to the nearest of left / center / right at the top of that display.
    private func didMove() {
        guard !snapping else { return }
        if NSEvent.pressedMouseButtons & 1 != 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in self?.didMove() }
            return
        }
        guard let screen = panel.screen else { return }
        let vf = screen.visibleFrame, mid = panel.frame.midX
        let candidates: [(BarAnchor, CGFloat)] = [(.left, vf.minX + Self.width / 2), (.center, vf.midX), (.right, vf.maxX - Self.width / 2)]
        anchor = candidates.min { abs($0.1 - mid) < abs($1.1 - mid) }!.0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            reposition(on: screen)
        }
    }

    private func screenUnderPointer() -> NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main
    }
}
