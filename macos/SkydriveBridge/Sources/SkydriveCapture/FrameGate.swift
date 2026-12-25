// Adapted from Freefall, app/Sources/FreefallClient/FrameGate.swift (MIT License, Copyright (c) 2026 Freefall contributors).
// See THIRD_PARTY_NOTICES.md for the full MIT notice. Logic unchanged.
import Foundation

/// Cheap change detection for screen frames: a dense 256 x 160 luma sample grid per frame; a frame counts as
/// changed when any sample moves by more than `threshold`. Returns the changed region in frame pixels.
public struct FrameGate: Sendable {
    public static let cols = 256, rows = 160
    public var threshold: Int
    public private(set) var last: [UInt8]?

    public init(threshold: Int = 6) { self.threshold = threshold }

    /// Sample a luma grid from 32-bit BGRA pixels.
    public static func grid(bytes: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: cols * rows)
        let p = bytes.assumingMemoryBound(to: UInt8.self)
        let xs = (0..<cols).map { min(width - 1, ($0 * width + width / 2) / cols) * 4 }
        for r in 0..<rows {
            let row = p + min(height - 1, (r * height + height / 2) / rows) * bytesPerRow
            for c in 0..<cols {
                let o = xs[c]
                out[r * cols + c] = UInt8((Int(row[o]) * 29 + Int(row[o + 1]) * 150 + Int(row[o + 2]) * 77) >> 8)
            }
        }
        return out
    }

    /// nil when unchanged, else the changed rect `[x, y, w, h]` in a `width` x `height` frame.
    public mutating func feed(_ grid: [UInt8], width: Int, height: Int) -> [Int]? {
        guard let prev = last, prev.count == grid.count else { last = grid; return [0, 0, width, height] }
        var minC = Int.max, minR = Int.max, maxC = -1, maxR = -1
        for i in 0..<grid.count where abs(Int(grid[i]) - Int(prev[i])) > threshold {
            let r = i / Self.cols, c = i % Self.cols
            minC = min(minC, c); maxC = max(maxC, c); minR = min(minR, r); maxR = max(maxR, r)
        }
        guard maxC >= 0 else { return nil }
        last = grid // keep the baseline until a change is reported so small updates accumulate
        let cw = Double(width) / Double(Self.cols), rh = Double(height) / Double(Self.rows)
        let x = Int(Double(minC) * cw), y = Int(Double(minR) * rh)
        return [x, y, Int(Double(maxC + 1) * cw) - x, Int(Double(maxR + 1) * rh) - y]
    }

    public mutating func reset() { last = nil }
}

/// The area that changed since the last frame that was really SENT. Frames held back by the rate limit still count.
public struct ChangedArea: Sendable {
    public private(set) var rect: [Int]?
    public init() {}
    public mutating func add(_ r: [Int]?) {
        guard let r, r.count == 4 else { return }
        guard let a = rect else { rect = r; return }
        let x = min(a[0], r[0]), y = min(a[1], r[1])
        rect = [x, y, max(a[0] + a[2], r[0] + r[2]) - x, max(a[1] + a[3], r[1] + r[3]) - y]
    }
    public mutating func take() -> [Int] { defer { rect = nil }; return rect ?? [] }
}
