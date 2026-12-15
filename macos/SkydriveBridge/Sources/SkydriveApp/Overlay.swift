// Overlay window setup adapted from Freefall, app/Sources/FreefallClient/UI/Overlay.swift
// (https://github.com/walidboulanouar/freefall, MIT License, Copyright (c) 2026 Freefall contributors; see
// THIRD_PARTY_NOTICES.md): one transparent, click-through panel per screen at screen-saver level, kept out of
// screen capture. The drawing (pointer ring, label pill) is our own, styled like the control bar.
import AppKit
import SwiftUI
import Observation
import SkydriveAppCore

final class OverlayPanel: NSPanel {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true // click-through: never intercepts the user's or the agent's input
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        sharingType = .none // and ScreenCapturer excludes this app anyway: the model never sees the overlay
        isReleasedWhenClosed = false
        setFrame(screen.frame, display: false)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor @Observable
final class OverlayState {
    var cue: OverlayCue?
    var serial = 0
}

/// Shows short-lived visual feedback for proposals and actions: where, what, and how it went.
@MainActor
final class OverlayController {
    private var panels: [OverlayPanel] = []
    private let state = OverlayState()
    private var hideTask: Task<Void, Never>?

    init() {
        rebuild()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
    }

    private func rebuild() {
        panels.forEach { $0.orderOut(nil) }
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        panels = NSScreen.screens.map { screen in
            let p = OverlayPanel(screen: screen)
            p.contentView = NSHostingView(rootView: OverlayView(state: state, screenFrame: screen.frame, mainHeight: mainHeight))
            return p
        }
    }

    func show(_ cue: OverlayCue) {
        state.cue = cue
        state.serial += 1
        panels.forEach { $0.orderFrontRegardless() }
        hideTask?.cancel()
        guard cue.kind != .confirming else { return } // stays until the user answers
        let serial = state.serial
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard let self, !Task.isCancelled, self.state.serial == serial else { return }
            self.state.cue = nil
            self.panels.forEach { $0.orderOut(nil) }
        }
    }

    func clear() { state.cue = nil; panels.forEach { $0.orderOut(nil) } }
}

private struct OverlayView: View {
    let state: OverlayState
    let screenFrame: CGRect
    let mainHeight: CGFloat
    @State private var pulse = false

    /// Quartz global (top-left of the main display, y down) -> this panel's SwiftUI space (top-left, y down).
    private func local(_ p: CGPoint) -> CGPoint? {
        let appKitY = mainHeight - p.y
        guard screenFrame.contains(CGPoint(x: p.x, y: appKitY)) else { return nil }
        return CGPoint(x: p.x - screenFrame.minX, y: screenFrame.maxY - appKitY)
    }

    private func color(_ k: OverlayCue.Kind) -> Color {
        switch k {
        case .proposed: Color(red: 0.35, green: 0.62, blue: 1.0)
        case .confirming: .yellow
        case .executing: .white
        case .done: .green
        case .refused: .red
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let cue = state.cue, let pt = cue.point.flatMap(local) {
                let c = color(cue.kind)
                Circle().stroke(c.opacity(0.9), lineWidth: 2.5)
                    .frame(width: 36, height: 36)
                    .scaleEffect(pulse ? 1.25 : 0.85).opacity(pulse ? 0.5 : 1)
                    .position(pt)
                Circle().fill(c).frame(width: 8, height: 8).position(pt)
                Text(cue.label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(.black.opacity(0.72)))
                    .overlay(Capsule().strokeBorder(c.opacity(0.6), lineWidth: 0.8))
                    .fixedSize()
                    .position(x: pt.x, y: pt.y + 38)
            }
        }
        .frame(width: screenFrame.width, height: screenFrame.height)
        .allowsHitTesting(false)
        .onAppear { withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true } }
        .animation(.easeOut(duration: 0.15), value: state.serial)
    }
}
