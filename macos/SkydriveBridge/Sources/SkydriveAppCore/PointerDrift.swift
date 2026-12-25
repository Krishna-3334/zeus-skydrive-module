import Foundation

/// Accumulate short bursts of real movement, never unrelated trackpad jitter.
public struct PointerDrift {
    private var x = 0.0, y = 0.0
    private var previous: TimeInterval?
    public init() {}

    public mutating func moved(dx: Double, dy: Double, at time: TimeInterval) -> Bool {
        if let previous, time - previous > 0.18 || time < previous {
            x = 0
            y = 0
        }
        previous = time
        x += dx
        y += dy
        return hypot(x, y) >= 12 || hypot(dx, dy) >= 12
    }
}
