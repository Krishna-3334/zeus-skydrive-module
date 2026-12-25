// Overlay window setup & ink drawings adapted from Freefall, app/Sources/FreefallClient/UI/Overlay.swift
// (https://github.com/walidboulanouar/freefall, MIT License, Copyright (c) 2026 Freefall contributors; see
// THIRD_PARTY_NOTICES.md): transparent, click-through panel per screen at screen-saver level, excluded from
// screen capture, with persistent circle/arrow/highlight drawings, smooth agent cursor, and per-drawing close X.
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
        ignoresMouseEvents = true // click-through everywhere except over a drawing's hover X button
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        sharingType = .none // and ScreenCapturer excludes this app anyway: the model never sees the overlay
        isReleasedWhenClosed = false
        setFrame(screen.frame, display: false)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct OverlayAnnotation: Identifiable, Equatable {
    let id = UUID()
    var shape: OverlayCue.Shape
    var point: CGPoint
    var label: String
    /// Global Quartz rect of the small X button to dismiss this drawing.
    var closeRect: CGRect {
        let anchor: CGPoint
        switch shape {
        case .circle(let r): anchor = CGPoint(x: point.x + r * 0.72, y: point.y - r * 0.72)
        case .highlight(let rect): anchor = CGPoint(x: rect.maxX, y: rect.minY)
        case .arrow(let from): anchor = CGPoint(x: (from.x + point.x) / 2 + 12, y: (from.y + point.y) / 2 - 14)
        default: anchor = CGPoint(x: point.x + 20, y: point.y - 20)
        }
        return CGRect(x: anchor.x - 11, y: anchor.y - 11, width: 22, height: 22)
    }
}

@MainActor @Observable
final class OverlayState {
    var cue: OverlayCue?
    var cursorPoint: CGPoint?
    var annotations: [OverlayAnnotation] = []
    var hoveredAnnotationID: UUID?
    var accent: OverlayAccentColor = .blue
    var serial = 0
}

/// Shows Skydive's agent cursor, short-lived action feedback, and persistent user-dismissible drawings.
@MainActor
final class OverlayController {
    private var panels: [OverlayPanel] = []
    private let state = OverlayState()
    private var hideTask: Task<Void, Never>?
    private var mouseMoveMonitor: Any?
    var onAnnotationCountChanged: ((Int) -> Void)?

    init() {
        refreshAccent()
        rebuild()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
        mouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor in self?.updateHoverHitTesting() }
        }
    }

    func refreshAccent() {
        let raw = UserDefaults.standard.string(forKey: Prefs.overlayColor) ?? ""
        state.accent = OverlayAccentColor(rawValue: raw) ?? .blue
    }

    private func rebuild() {
        panels.forEach { $0.orderOut(nil) }
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        panels = NSScreen.screens.map { screen in
            let p = OverlayPanel(screen: screen)
            p.contentView = NSHostingView(rootView: OverlayView(
                state: state,
                screenFrame: screen.frame,
                mainHeight: mainHeight,
                onDismissAnnotation: { [weak self] id in self?.removeAnnotation(id) }
            ))
            return p
        }
    }

    func show(_ cue: OverlayCue) {
        refreshAccent()
        if case .clear = cue.shape {
            clearAnnotations()
            return
        }
        if cue.persistent, let pt = cue.point {
            state.annotations.append(OverlayAnnotation(shape: cue.shape, point: pt, label: cue.label))
            if state.annotations.count > 12 { state.annotations.removeFirst(state.annotations.count - 12) }
            onAnnotationCountChanged?(state.annotations.count)
            panels.forEach { $0.orderFrontRegardless() }
            return
        }

        state.cue = cue
        if let pt = cue.point { state.cursorPoint = pt }
        state.serial += 1
        panels.forEach { $0.orderFrontRegardless() }
        hideTask?.cancel()
        guard cue.kind != .confirming else { return } // stays until the user answers
        let serial = state.serial
        let duration: UInt64 = (cue.shape == .explain) ? 4_500_000_000 : 1_800_000_000
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: duration)
            guard let self, !Task.isCancelled, self.state.serial == serial else { return }
            self.state.cue = nil
            if self.state.annotations.isEmpty {
                self.state.cursorPoint = nil
                self.panels.forEach { $0.orderOut(nil) }
            }
        }
    }

    func removeAnnotation(_ id: UUID) {
        state.annotations.removeAll { $0.id == id }
        if state.hoveredAnnotationID == id { state.hoveredAnnotationID = nil }
        onAnnotationCountChanged?(state.annotations.count)
        updateHoverHitTesting()
        if state.annotations.isEmpty && state.cue == nil {
            state.cursorPoint = nil
            panels.forEach { $0.orderOut(nil) }
        }
    }

    func clearAnnotations() {
        state.annotations.removeAll()
        state.hoveredAnnotationID = nil
        onAnnotationCountChanged?(0)
        panels.forEach { $0.ignoresMouseEvents = true }
        if state.cue == nil {
            state.cursorPoint = nil
            panels.forEach { $0.orderOut(nil) }
        }
    }

    func clear() {
        state.cue = nil
        state.cursorPoint = nil
        clearAnnotations()
        panels.forEach { $0.orderOut(nil) }
    }

    /// Enable mouse events on the overlay panel ONLY while the user's pointer hovers a drawing's X button.
    private func updateHoverHitTesting() {
        guard !state.annotations.isEmpty else {
            if panels.contains(where: { !$0.ignoresMouseEvents }) {
                panels.forEach { $0.ignoresMouseEvents = true }
            }
            state.hoveredAnnotationID = nil
            return
        }
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let appKitPt = NSEvent.mouseLocation
        let quartzPt = CGPoint(x: appKitPt.x, y: mainHeight - appKitPt.y)
        let hit = state.annotations.last { $0.closeRect.insetBy(dx: -6, dy: -6).contains(quartzPt) }
        state.hoveredAnnotationID = hit?.id
        let shouldIgnore = (hit == nil)
        for p in panels where p.ignoresMouseEvents != shouldIgnore {
            p.ignoresMouseEvents = shouldIgnore
        }
    }
}

private struct OverlayView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let state: OverlayState
    let screenFrame: CGRect
    let mainHeight: CGFloat
    let onDismissAnnotation: (UUID) -> Void
    @State private var pulse = false

    /// Quartz global (top-left of the main display, y down) -> this panel's SwiftUI space (top-left, y down).
    private func local(_ p: CGPoint) -> CGPoint? {
        let appKitY = mainHeight - p.y
        guard screenFrame.contains(CGPoint(x: p.x, y: appKitY)) else { return nil }
        return CGPoint(x: p.x - screenFrame.minX, y: screenFrame.maxY - appKitY)
    }

    private var accentColor: Color {
        switch state.accent {
        case .blue: Color(red: 0.28, green: 0.58, blue: 1.0)
        case .emerald: Color(red: 0.18, green: 0.78, blue: 0.52)
        case .amber: Color(red: 0.96, green: 0.65, blue: 0.16)
        case .violet: Color(red: 0.64, green: 0.44, blue: 0.98)
        case .rose: Color(red: 0.96, green: 0.34, blue: 0.48)
        }
    }

    private func color(_ k: OverlayCue.Kind) -> Color {
        switch k {
        case .proposed, .annotation: accentColor
        case .confirming: .yellow
        case .executing: .white
        case .done: .green
        case .refused: .red
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            annotationsLayer
            if let cue = state.cue, let pt = cue.point.flatMap(local) {
                let c = color(cue.kind)
                Circle().stroke(c.opacity(0.9), lineWidth: 2.5)
                    .frame(width: 36, height: 36)
                    .scaleEffect(pulse ? 1.28 : 0.86).opacity(pulse ? 0.45 : 1)
                    .position(pt)
                    .allowsHitTesting(false)
                // Smooth Skydive agent cursor badge
                agentCursor(color: c)
                    .position(x: pt.x + (pt.x > screenFrame.width - 68 ? -38 : 38), y: pt.y + (pt.y > screenFrame.height - 52 ? -20 : 20)) // beside the target, never covering it
                    .allowsHitTesting(false)
                    .animation(reduceMotion ? nil : .spring(response: 0.21, dampingFraction: 0.94), value: pt)

                if !cue.label.isEmpty {
                    Text(cue.label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(3)
                        .frame(maxWidth: 280)
                        .padding(.horizontal, 11).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.black.opacity(0.78)))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(c.opacity(0.65), lineWidth: 0.9))
                        .fixedSize()
                        .position(x: min(max(150, pt.x), screenFrame.width - 150), y: pt.y > screenFrame.height - 100 ? pt.y - 60 : pt.y + 54)
                        .allowsHitTesting(false)
                }
            } else if let cue = state.cue, cue.shape == .explain, !cue.label.isEmpty {
                Text(cue.label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.82)))
                    .overlay(Capsule().strokeBorder(accentColor.opacity(0.65), lineWidth: 1))
                    .position(x: screenFrame.width / 2, y: 112)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: screenFrame.width, height: screenFrame.height)
        .onAppear { guard !reduceMotion else { return }; withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true } }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: state.serial)
    }

    @ViewBuilder private var annotationsLayer: some View {
        ForEach(state.annotations) { ann in
            if let pt = local(ann.point) {
                ZStack(alignment: .topLeading) {
                    annotationShape(ann, localPoint: pt)
                        .allowsHitTesting(false)
                    if let closePt = local(CGPoint(x: ann.closeRect.midX, y: ann.closeRect.midY)) {
                        Button { onDismissAnnotation(ann.id) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 18, height: 18)
                                .background(Circle().fill(state.hoveredAnnotationID == ann.id ? Color.red : Color.black.opacity(0.72)))
                                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.8))
                        }
                        .buttonStyle(.plain)
                        .position(closePt)
                        .help("Remove drawing")
                    }
                }
            }
        }
    }

    @ViewBuilder private func annotationShape(_ ann: OverlayAnnotation, localPoint pt: CGPoint) -> some View {
        let c = accentColor
        switch ann.shape {
        case .circle(let r):
            ZStack {
                Circle().stroke(c, lineWidth: 3)
                    .frame(width: r * 2, height: r * 2)
                    .shadow(color: c.opacity(0.45), radius: 6)
                    .position(pt)
                if !ann.label.isEmpty {
                    annotationLabel(ann.label, color: c)
                        .position(x: pt.x, y: pt.y + r + 18)
                }
            }
        case .highlight(let rect):
            let localOrigin = local(rect.origin) ?? pt
            let r = CGRect(origin: localOrigin, size: rect.size)
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(c.opacity(0.14))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(c, lineWidth: 2.5))
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                if !ann.label.isEmpty {
                    annotationLabel(ann.label, color: c)
                        .position(x: r.midX, y: r.maxY + 16)
                }
            }
        case .arrow(let from):
            if let fromPt = local(from) {
                ZStack {
                    Canvas { ctx, _ in
                        Self.drawArrow(&ctx, from: fromPt, to: pt, color: c)
                    }
                    if !ann.label.isEmpty {
                        annotationLabel(ann.label, color: c)
                            .position(x: (fromPt.x + pt.x) / 2, y: (fromPt.y + pt.y) / 2 + 20)
                    }
                }
            }
        default:
            EmptyView()
        }
    }

    private func annotationLabel(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.9)))
            .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
            .fixedSize()
    }

    private func agentCursor(color: Color) -> some View {
        HStack(spacing: 3) {
            BlossomView(size: 24)
            Text("Skydrive")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 1.5)
                .background(Capsule().fill(color.opacity(0.9)))
        }
    }

    private static func drawArrow(_ c: inout GraphicsContext, from a: CGPoint, to b: CGPoint, color: Color) {
        let angle = atan2(b.y - a.y, b.x - a.x), head: CGFloat = 14
        var line = Path()
        line.move(to: a)
        line.addLine(to: CGPoint(x: b.x - cos(angle) * head * 0.6, y: b.y - sin(angle) * head * 0.6))
        c.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
        var tip = Path()
        tip.move(to: b)
        tip.addLine(to: CGPoint(x: b.x - cos(angle - .pi / 7) * head, y: b.y - sin(angle - .pi / 7) * head))
        tip.addLine(to: CGPoint(x: b.x - cos(angle + .pi / 7) * head, y: b.y - sin(angle + .pi / 7) * head))
        tip.closeSubpath()
        c.fill(tip, with: .color(color))
    }
}
