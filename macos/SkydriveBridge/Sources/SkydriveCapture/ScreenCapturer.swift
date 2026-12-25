// Adapted from Freefall, app/Sources/FreefallClient/Capture.swift (MIT License, Copyright (c) 2026 Freefall contributors).
// See THIRD_PARTY_NOTICES.md. Kept: SCStream setup, SCFrameStatus + luma-diff change gating, heartbeat frames,
// downscale to a 1280 px long edge, JPEG via ImageIO, excluding our own app's windows.
// Dropped: Freefall's Private/target-app mode, window masking and crop tracking (Skydive shares the screen).
// Added: a bounded in-flight budget (backpressure) and no disk storage of any frame.
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One encoded frame. Lives in memory only; never written to disk.
public struct CapturedFrame: Sendable {
    public var jpeg: Data
    public var seq: Int
    public var capturedAtMs: Int64
    public var width: Int
    public var height: Int
    public var display: DisplayGeometry
    /// Changed region in frame pixels; empty for a heartbeat (same picture).
    public var changedRect: [Int]
    public var mapping: FrameMapping { FrameMapping(shotW: width, shotH: height, display: display) }
}

public struct CaptureOptions: Sendable {
    public var maxFPS: Double = 4
    public var maxEdge: Int = 1280
    public var jpegQuality: Double = 0.7
    /// Send at least one frame this often even when nothing changed (s).
    public var heartbeat: Double = 2.0
    public var displayID: CGDirectDisplayID = CGMainDisplayID()
    public init() {}
}

/// Decides whether a frame goes out. Pure, so it is unit-tested without ScreenCaptureKit.
public struct FrameSampler: Sendable {
    public var minInterval: Double
    public var heartbeat: Double
    public var maxInFlight: Int
    public private(set) var lastSent: Double = -.infinity
    public private(set) var inFlight = 0
    public private(set) var dropped = 0
    public init(maxFPS: Double, heartbeat: Double, maxInFlight: Int = 1) {
        minInterval = 1 / max(0.1, maxFPS); self.heartbeat = heartbeat; self.maxInFlight = maxInFlight
    }
    /// `changed`: the gate reported new pixels. Returns true when this frame should be encoded and sent.
    public mutating func shouldSend(now: Double, changed: Bool) -> Bool {
        guard now - lastSent >= minInterval else { return false }
        guard changed || now - lastSent >= heartbeat else { return false }
        guard inFlight < maxInFlight else { dropped += 1; return false } // backpressure: the socket is still busy
        inFlight += 1; lastSent = now
        return true
    }
    public mutating func sent() { inFlight = max(0, inFlight - 1) }
}

/// Continuous ScreenCaptureKit capture of one display, excluding this app's own windows (control bar, overlay).
public final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let options: CaptureOptions
    private let onFrame: @Sendable (CapturedFrame) -> Void
    public var onError: (@Sendable (String) -> Void)?
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "skydrive.capture")
    private var gate = FrameGate()
    private var area = ChangedArea()
    private var sampler: FrameSampler
    private var seq = 0
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private let display: DisplayGeometry
    private let lock = NSLock()
    private var stopped = false

    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }
    /// Shows the system prompt once. Call only from an explicit user action.
    @discardableResult public static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    public init(options: CaptureOptions = CaptureOptions(), onFrame: @escaping @Sendable (CapturedFrame) -> Void) {
        self.options = options
        self.onFrame = onFrame
        self.display = Displays.geometry(for: options.displayID)
        self.sampler = FrameSampler(maxFPS: options.maxFPS, heartbeat: options.heartbeat)
    }

    public func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == options.displayID }) ?? content.displays.first else {
            throw NSError(domain: "Skydrive", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display to capture"])
        }
        let me = ProcessInfo.processInfo.processIdentifier
        let own = content.applications.filter { $0.processID == me }
        let filter = SCContentFilter(display: scDisplay, excludingApplications: own, exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        let (w, h) = FrameMapping.frameSize(widthPt: display.widthPt, heightPt: display.heightPt, scale: display.scale, maxEdge: options.maxEdge)
        cfg.width = w; cfg.height = h
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, options.maxFPS.rounded())))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true
        cfg.queueDepth = 3
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if isStopped { return }
        try await s.startCapture()
        lock.withLock { stream = s }
        if isStopped { stop() }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    public func stop() {
        let s: SCStream? = lock.withLock { stopped = true; let s = stream; stream = nil; return s }
        Task { try? await s?.stopCapture() }
    }

    /// The transport finished sending a frame (or dropped it): frees one in-flight slot.
    public func frameDelivered() { queue.async { self.sampler.sent() } }

    public func stream(_ stream: SCStream, didStopWithError error: Error) { onError?("Screen capture stopped: \(error.localizedDescription)") }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let pb = sb.imageBuffer, !isStopped else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let now = ProcessInfo.processInfo.systemUptime
        if let raw = info?[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status != .complete {
            guard status == .idle else { return } // blank/suspended: nothing to send
        } else {
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let grid = CVPixelBufferGetBaseAddress(pb).map { FrameGate.grid(bytes: $0, width: w, height: h, bytesPerRow: CVPixelBufferGetBytesPerRow(pb)) }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            guard let grid else { return }
            area.add(gate.feed(grid, width: w, height: h))
        }
        guard sampler.shouldSend(now: now, changed: area.rect != nil) else { return }
        guard let jpeg = Self.jpeg(CIImage(cvPixelBuffer: pb), quality: options.jpegQuality, context: ci) else { sampler.sent(); return }
        seq += 1
        onFrame(CapturedFrame(jpeg: jpeg, seq: seq, capturedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                              width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), display: display, changedRect: area.take()))
    }

    public static func jpeg(_ img: CIImage, quality: Double, context: CIContext) -> Data? {
        guard let cg = context.createCGImage(img, from: img.extent) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
