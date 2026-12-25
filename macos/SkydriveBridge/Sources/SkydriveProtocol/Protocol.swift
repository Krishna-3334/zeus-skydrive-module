import Foundation
import CryptoKit

/// Protocol v1 constants. Must match src/brain/protocol.js and docs/swift_node_protocol.md.
public enum BrainProtocol {
    public static let version = 1
    public static let supportedVersions = [1]
    public static let path = "/v1/brain"
    public static let authLabel = "skydrive-brain-auth-v1"
    public static let defaultURL = URL(string: "ws://127.0.0.1:8765/v1/brain")!
}

/// Any JSON value, for the `data` payload.
public enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): if n.rounded() == n && abs(n) < 9e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .bool(let b): try c.encode(b)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }
    public subscript(_ key: String) -> JSONValue? { if case .object(let o) = self { return o[key] }; return nil }
    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var double: Double? { if case .number(let n) = self { return n }; return nil }
    public var int: Int? { double.flatMap { $0.rounded() == $0 ? Int($0) : nil } }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
}

/// `{v, type, id, ts, session?, data}`
public struct Envelope: Codable, Equatable, Sendable {
    public var v: Int
    public var type: String
    public var id: String
    public var ts: Int64
    public var session: String?
    public var data: JSONValue

    public init(type: String, session: String? = nil, data: [String: JSONValue] = [:], id: String = Envelope.newID(), ts: Int64 = Envelope.nowMs()) {
        self.v = BrainProtocol.version; self.type = type; self.id = id; self.ts = ts; self.session = session; self.data = .object(data)
    }
    public static func newID() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
    public static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    public func encoded() throws -> String {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        return String(decoding: try enc.encode(self), as: UTF8.self)
    }
    public static func decode(_ text: String) throws -> Envelope { try JSONDecoder().decode(Envelope.self, from: Data(text.utf8)) }
}

public enum Auth {
    /// HMAC-SHA256(secret, "skydrive-brain-auth-v1\n<server_nonce>\n<client_nonce>") as lowercase hex.
    public static func mac(secretHex: String, serverNonce: String, clientNonce: String) -> String? {
        guard let key = Data(hexString: secretHex) else { return nil }
        let msg = Data("\(BrainProtocol.authLabel)\n\(serverNonce)\n\(clientNonce)".utf8)
        let code = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: key))
        return Data(code).hexString
    }
    public static func newNonce() -> String {
        var g = SystemRandomNumberGenerator()
        return Data((0..<16).map { _ in UInt8.random(in: 0...255, using: &g) }).hexString
    }
}

/// Binary screenshot frame: [u32 BE header length][header JSON][image bytes].
public enum BinaryFrame {
    public static func encode(session: String, frameID: String, seq: Int, capturedAt: Int64, width: Int, height: Int,
                              format: String = "jpeg", changedRect: [Int]? = nil, image: Data) throws -> Data {
        var fields: [String: JSONValue] = [
            "frame_id": .string(frameID), "seq": .number(Double(seq)), "captured_at": .number(Double(capturedAt)),
            "width": .number(Double(width)), "height": .number(Double(height)), "format": .string(format),
            "byte_length": .number(Double(image.count)),
        ]
        // Empty = nothing changed since the last frame (sent as a zero-size area). nil = not known (left out).
        if let r = changedRect, r.isEmpty || r.count == 4 {
            let v = r.isEmpty ? [0, 0, 0, 0] : r
            fields["changed_rect"] = .object(["x": .number(Double(v[0])), "y": .number(Double(v[1])), "w": .number(Double(v[2])), "h": .number(Double(v[3]))])
        }
        let header = Envelope(type: "frame", session: session, data: fields)
        let h = try JSONEncoder().encode(header)
        var len = UInt32(h.count).bigEndian
        var out = Data(bytes: &len, count: 4); out.append(h); out.append(image)
        return out
    }
}

extension Data {
    public init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var d = Data(capacity: hexString.count / 2); var i = hexString.startIndex
        while i < hexString.endIndex {
            let j = hexString.index(i, offsetBy: 2)
            guard let b = UInt8(hexString[i..<j], radix: 16) else { return nil }
            d.append(b); i = j
        }
        self = d
    }
    public var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
