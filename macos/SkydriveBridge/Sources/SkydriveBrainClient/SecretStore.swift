import Foundation
import Security
import SkydriveProtocol

/// Where the per-installation brain secret lives on the Swift side.
public protocol SecretStore: Sendable {
    /// Returns the secret, creating and saving a new random one on first use.
    func loadOrCreate() throws -> String
}

public enum SecretStoreError: Error { case keychain(OSStatus), random(OSStatus), malformed }

func newSecretHex() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    let st = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard st == errSecSuccess else { throw SecretStoreError.random(st) }
    return Data(bytes).hexString
}

/// Login Keychain, generic password, this device only, available after first unlock.
/// The secret never touches disk outside the Keychain. It reaches the brain only over its stdin pipe.
public struct KeychainSecretStore: SecretStore {
    public let service: String
    public let account: String
    public init(service: String = "com.zeus.skydrive.brain", account: String = "installation-secret") { self.service = service; self.account = account }

    public func loadOrCreate() throws -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        let st = SecItemCopyItemMatching(query, &out)
        if st == errSecSuccess, let d = out as? Data, let s = String(data: d, encoding: .utf8) {
            guard s.count >= 64, Data(hexString: s) != nil else { throw SecretStoreError.malformed }
            return s
        }
        guard st == errSecItemNotFound else { throw SecretStoreError.keychain(st) }
        let secret = try newSecretHex()
        let add: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                  kSecAttrAccount as String: account, kSecValueData as String: Data(secret.utf8),
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let addSt = SecItemAdd(add as CFDictionary, nil)
        guard addSt == errSecSuccess else { throw SecretStoreError.keychain(addSt) }
        return secret
    }
}

private func SecItemCopyItemMatching(_ q: [String: Any], _ out: inout CFTypeRef?) -> OSStatus { SecItemCopyMatching(q as CFDictionary, &out) }

/// For tests and ephemeral runs only. Nothing persists.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock(); private var value: String?
    public init(_ value: String? = nil) { self.value = value }
    public func loadOrCreate() throws -> String { try lock.withLock { if let v = value { return v }; let v = try newSecretHex(); value = v; return v } }
}

/// A provider API key in the login Keychain (this device only). Read by the app, handed to the brain over stdin.
public struct ProviderKeyStore: Sendable {
    public let service = "com.zeus.skydrive.provider"
    public let account: String
    public init(provider: String) { account = "\(provider)-api-key" }

    private var base: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] }

    public func load() -> String? {
        var q = base; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    public var exists: Bool { load() != nil }

    public func save(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 512, !trimmed.contains("\n") else { throw SecretStoreError.malformed }
        delete()
        var add = base
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let st = SecItemAdd(add as CFDictionary, nil)
        guard st == errSecSuccess else { throw SecretStoreError.keychain(st) }
    }
    public func delete() { SecItemDelete(base as CFDictionary) }
}
