// Adapted from Freefall (https://github.com/walidboulanouar/freefall, MIT License, Copyright (c) 2026 Freefall contributors):
// app/Sources/FreefallCore/Mapping.swift and app/Sources/FreefallClient/Displays.swift.
// See THIRD_PARTY_NOTICES.md for the full MIT notice.
import CoreGraphics
import Foundation

/// A display in Quartz global points: origin at the main display's top-left, Y down.
public struct DisplayGeometry: Equatable, Sendable {
    public var id: UInt32
    public var x: Double, y: Double, widthPt: Double, heightPt: Double, scale: Double
    public init(id: UInt32, x: Double, y: Double, widthPt: Double, heightPt: Double, scale: Double) {
        self.id = id; self.x = x; self.y = y; self.widthPt = widthPt; self.heightPt = heightPt; self.scale = scale
    }
    public func contains(_ gx: Double, _ gy: Double) -> Bool { gx >= x && gx < x + widthPt && gy >= y && gy < y + heightPt }
}

/// Screenshot pixels <-> Quartz global points. Pure math. Retina is handled by mapping to points.
public struct FrameMapping: Equatable, Sendable {
    public var shotW: Int, shotH: Int
    public var display: DisplayGeometry
    public init(shotW: Int, shotH: Int, display: DisplayGeometry) {
        self.shotW = max(1, shotW); self.shotH = max(1, shotH); self.display = display
    }

    /// Size of a frame whose long edge is capped at `maxEdge` pixels.
    public static func frameSize(widthPt: Double, heightPt: Double, scale: Double, maxEdge: Int = 1280) -> (Int, Int) {
        let pw = widthPt * scale, ph = heightPt * scale
        let k = max(pw, ph) > Double(maxEdge) ? Double(maxEdge) / max(pw, ph) : 1.0
        return (max(1, Int((pw * k).rounded())), max(1, Int((ph * k).rounded())))
    }

    /// Frame pixel -> global point (clamped into the frame).
    public func toGlobal(_ x: Double, _ y: Double) -> CGPoint {
        let cx = min(max(x, 0), Double(shotW - 1)), cy = min(max(y, 0), Double(shotH - 1))
        return CGPoint(x: display.x + (cx + 0.5) * display.widthPt / Double(shotW),
                       y: display.y + (cy + 0.5) * display.heightPt / Double(shotH))
    }

    /// Global point -> frame pixel, or nil when not on this display.
    public func toShot(_ gx: Double, _ gy: Double) -> (x: Int, y: Int)? {
        let lx = gx - display.x, ly = gy - display.y
        guard lx >= 0, lx < display.widthPt, ly >= 0, ly < display.heightPt else { return nil }
        return (Int(lx * Double(shotW) / display.widthPt), Int(ly * Double(shotH) / display.heightPt))
    }
}

public enum Displays {
    public static func geometry(for id: CGDirectDisplayID) -> DisplayGeometry {
        let b = CGDisplayBounds(id)
        var scale = 1.0
        if let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 { scale = Double(mode.pixelWidth) / Double(mode.width) }
        return DisplayGeometry(id: id, x: b.origin.x, y: b.origin.y, widthPt: b.width, heightPt: b.height, scale: scale)
    }

    public static func all() -> [DisplayGeometry] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let main = CGMainDisplayID()
        return ids.sorted { a, _ in a == main }.map(geometry(for:))
    }

    /// The display containing a global point (e.g. the pointer), else the main display.
    public static func containing(_ p: CGPoint) -> DisplayGeometry {
        all().first { $0.contains(p.x, p.y) } ?? geometry(for: CGMainDisplayID())
    }
}
