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
}

/// A borderless, non-activating panel: it floats above normal windows and can take keyboard focus for the
/// text field without activating the app or stealing the frontmost app's main window.
final class ControlBarPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: ControlBarController.width, height: 80),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false // the SwiftUI card draws its own shadow
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .utilityWindow
        isReleasedWhenClosed = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

enum BarAnchor: String, CaseIterable, Identifiable {
    case left, center, right
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

@MainActor
final class ControlBarController {
    static let width: CGFloat = 640
    private let panel = ControlBarPanel()
    private let state: BarState
    private var contentHeight: CGFloat = 80
    private var snapping = false
    private var observers: [NSObjectProtocol] = []

    init(model: AppModel, state: BarState, voice: VoiceInput, openSettings: @escaping () -> Void) {
        self.state = state
        let root = ControlBarView(model: model, state: state, voice: voice, openSettings: openSettings,
                                  onHeight: { [weak self] h in self?.setHeight(h) })
        let host = NSHostingView(rootView: root)
        host.sizingOptions = [] // the controller sizes the panel; SwiftUI reports its height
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

    func hide() { panel.orderOut(nil); state.visible = false }

    func toggle() {
        if panel.isVisible { hide() } else { show(); focus() }
    }

    func focus() {
        panel.makeKey()
        state.focusRequests += 1
    }

    /// Top edge of the visible frame (below the menu bar), at the chosen anchor.
    func reposition(on screen: NSScreen? = nil) {
        guard let screen = screen ?? panel.screen ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let x: CGFloat
        switch anchor {
        case .left: x = vf.minX + 8
        case .center: x = vf.midX - Self.width / 2
        case .right: x = vf.maxX - Self.width - 8
        }
        snapping = true
        panel.setFrame(NSRect(x: x, y: vf.maxY - contentHeight, width: Self.width, height: contentHeight), display: true)
        snapping = false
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
