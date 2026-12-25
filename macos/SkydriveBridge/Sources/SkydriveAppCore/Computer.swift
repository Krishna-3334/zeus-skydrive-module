import Foundation
import CoreGraphics
import SkydriveCapture
import SkydriveExecutor

/// Geometry of recently sent frames, by frame id, so a proposal's pixel coordinates are mapped with the
/// geometry of the frame the model actually saw. Bounded; thread-safe (read on the client queue by the gate).
public final class FrameMappingStore: @unchecked Sendable {
    private let lock = NSLock()
    private var order: [String] = []
    private var map: [String: (m: FrameMapping, at: Date)] = [:]
    private let limit: Int
    private let now: @Sendable () -> Date
    public init(limit: Int = 240, now: @escaping @Sendable () -> Date = Date.init) { self.limit = limit; self.now = now }

    public func record(_ id: String, _ m: FrameMapping) {
        lock.withLock {
            map[id] = (m, now()); order.append(id)
            while order.count > limit { map.removeValue(forKey: order.removeFirst()) }
        }
    }
    /// The named frame's mapping. A named frame that is unknown or already evicted gives nil (never another
    /// frame's geometry: that could aim a click at the wrong place). No id: the latest frame.
    /// `maxAge`: also nil when that frame is older than this (stale coordinates).
    public func mapping(for id: String?, maxAge: TimeInterval = .infinity) -> FrameMapping? {
        lock.withLock {
            guard let e = id.map({ map[$0] }) ?? order.last.flatMap({ map[$0] }) else { return nil }
            return now().timeIntervalSince(e.at) <= maxAge ? e.m : nil
        }
    }
    public func clear() { lock.withLock { order.removeAll(); map.removeAll() } }
    public var count: Int { lock.withLock { order.count } }
}

/// Source of screen frames. Real: ScreenCaptureKit. Tests: synthetic frames (no permission needed).
public protocol FrameSource: AnyObject, Sendable {
    var hasPermission: Bool { get }
    /// Shows the system prompt. Only called right after an explicit user action (starting a session).
    func requestPermission()
    func start(onFrame: @escaping @Sendable (CapturedFrame) -> Void, onError: @escaping @Sendable (String) -> Void) async throws
    func stop()
    /// One frame finished sending (or was dropped): frees the in-flight slot (backpressure).
    func frameDelivered()
}

public final class ScreenFrameSource: FrameSource, @unchecked Sendable {
    private var capturer: ScreenCapturer?
    private let lock = NSLock()
    public var options = CaptureOptions()
    public init() {}
    public var hasPermission: Bool { ScreenCapturer.hasPermission }
    public func requestPermission() { ScreenCapturer.requestPermission() }
    public func start(onFrame: @escaping @Sendable (CapturedFrame) -> Void, onError: @escaping @Sendable (String) -> Void) async throws {
        let c = ScreenCapturer(options: options, onFrame: onFrame)
        c.onError = onError
        lock.withLock { capturer = c }
        try await c.start()
    }
    public func stop() { lock.withLock { let c = capturer; capturer = nil; return c }?.stop() }
    public func frameDelivered() { lock.withLock { capturer }?.frameDelivered() }
}

/// What the overlay should show. Points are Quartz global (top-left origin of the main display).
public struct OverlayCue: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case proposed, confirming, executing, done, refused, annotation }
    public enum Shape: Equatable, Sendable {
        case point
        case circle(radius: CGFloat)
        case arrow(from: CGPoint)
        case highlight(rect: CGRect)
        case explain
        case clear
    }
    public var kind: Kind
    public var shape: Shape
    public var point: CGPoint?
    public var label: String
    public var persistent: Bool

    public init(kind: Kind, shape: Shape = .point, point: CGPoint?, label: String, persistent: Bool = false) {
        self.kind = kind; self.shape = shape; self.point = point; self.label = label; self.persistent = persistent
    }
}

public enum ActionSpeed: String, CaseIterable, Sendable, Identifiable {
    case deliberate, balanced, fast
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .deliberate: "Deliberate"
        case .balanced: "Balanced"
        case .fast: "Fast"
        }
    }
    public var stepDelaySeconds: TimeInterval {
        switch self {
        case .deliberate: 0.35
        case .balanced: 0.12
        case .fast: 0.02
        }
    }
}

public enum OverlayAccentColor: String, CaseIterable, Sendable, Identifiable {
    case blue, emerald, amber, violet, rose
    public var id: String { rawValue }
    public var label: String { rawValue.capitalized }
}

public struct UsageTotals: Equatable, Sendable {
    public var requests: Int = 0
    public var instantCommands: Int = 0
    public var promptTokens: Int = 0
    public var completionTokens: Int = 0
    public var totalTokens: Int = 0
    public init() {}
}

public struct PendingConfirmation: Equatable, Sendable {
    public var actionID: String
    public var summary: String
    public var reasons: [String]
    public var deadline: Date
}
