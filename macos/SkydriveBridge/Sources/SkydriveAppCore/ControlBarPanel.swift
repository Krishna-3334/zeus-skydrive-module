import AppKit
import os

/// A borderless, non-activating panel: it floats above normal windows and can take keyboard focus for the
/// text field without activating the app or stealing the frontmost app's main window.
public final class ControlBarPanel: NSPanel {
    // A nonactivating panel can own the keyboard while AX reports the other app.
    // Mirror AppKit transitions for the background safety check.
    private nonisolated static let keyPanel = OSAllocatedUnfairLock<ObjectIdentifier?>(initialState: nil)
    nonisolated static var holdsKeyboard: Bool { keyPanel.withLock { $0 != nil } }

    public override func becomeKey() {
        let id = ObjectIdentifier(self)
        Self.keyPanel.withLock { $0 = id }
        super.becomeKey()
    }

    public override func resignKey() {
        super.resignKey()
        let id = ObjectIdentifier(self)
        Self.keyPanel.withLock { if $0 == id { $0 = nil } }
    }

    public init(width: CGFloat, height: CGFloat = 80) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false // the SwiftUI surfaces draw their own shadows
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .none // releaseKeyboard() takes it off screen and back; that must not animate
        isReleasedWhenClosed = false
    }
    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    /// Hands the keyboard back to the app in front. Activating that app is not enough: it is already active, so macOS
    /// does nothing and this panel keeps receiving every key. Leaving the screen is what ends key status.
    public func releaseKeyboard() {
        makeFirstResponder(nil)
        if isKeyWindow, isVisible { orderOut(nil); orderFrontRegardless() }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            front.activate()
        }
    }
}
