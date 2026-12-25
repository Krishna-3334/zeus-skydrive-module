import CoreGraphics
import Foundation

/// Asks the control bar to move off the points an action is about to use. The screenshots the AI sees leave the bar
/// out, so it can aim at something the bar covers. The gate still refuses anything that would land on Skydrive itself.
public final class BarClearance: @unchecked Sendable {
    /// Moves the bar when it covers one of the points (global, top-left origin). Returns true when it moved.
    @MainActor public var move: (([CGPoint]) -> Bool)?
    private let timeout: DispatchTimeInterval
    public init(timeout: DispatchTimeInterval = .milliseconds(250)) { self.timeout = timeout }

    /// Waits only briefly for the main thread: it may itself be waiting for the queue this runs on.
    public func clear(_ points: [CGPoint]) -> Bool {
        if Thread.isMainThread { return MainActor.assumeIsolated { move?(points) ?? false } }
        let done = DispatchSemaphore(value: 0), result = Result()
        DispatchQueue.main.async {
            MainActor.assumeIsolated { result.moved = self.move?(points) ?? false }
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success && result.moved
    }
    private final class Result: @unchecked Sendable { var moved = false } // written before signal, read after wait
}
