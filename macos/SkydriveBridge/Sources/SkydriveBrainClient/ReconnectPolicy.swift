import Foundation

/// Exponential backoff with jitter and a cap. Pure and deterministic given a random source, so it can be tested.
public struct ReconnectPolicy: Sendable {
    public var initialDelay: Double = 0.25
    public var multiplier: Double = 2.0
    public var maxDelay: Double = 10.0
    /// Fraction of the delay to randomize, ±jitter (0.2 = ±20%). Spreads retries out.
    public var jitter: Double = 0.2
    /// Consecutive failed attempts before the brain counts as permanently unavailable.
    public var maxAttempts: Int = 10
    public init(initialDelay: Double = 0.25, multiplier: Double = 2.0, maxDelay: Double = 10.0, jitter: Double = 0.2, maxAttempts: Int = 10) {
        self.initialDelay = initialDelay; self.multiplier = multiplier; self.maxDelay = maxDelay; self.jitter = jitter; self.maxAttempts = maxAttempts
    }

    /// Delay before attempt `n` (1-based). `random` must return a value in 0...1.
    public func delay(attempt n: Int, random: () -> Double = { Double.random(in: 0...1) }) -> Double {
        let base = min(maxDelay, initialDelay * pow(multiplier, Double(max(0, n - 1))))
        let spread = base * jitter * (random() * 2 - 1)
        return max(0.05, min(maxDelay, base + spread))
    }
}

/// Why a connection ended, and whether retrying can help.
public enum DisconnectKind: Equatable, Sendable {
    case transient(String)   // crash, network, heartbeat, shutdown: retry with backoff
    case fatal(String)       // auth failed, version mismatch: retrying cannot help
    case userInitiated       // shutdown() or disconnect(): never retry

    /// Classify a WebSocket close code (protocol v1 close codes).
    public static func from(closeCode: Int, reason: String) -> DisconnectKind {
        switch closeCode {
        case 4401: return .fatal("authentication failed")
        case 4406: return .fatal("protocol version not supported")
        default: return .transient("closed (\(closeCode)) \(reason)")
        }
    }
}
