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

/// An ad-hoc signed build is a new app to macOS after every rebuild, so reading a saved item would ask for the login
/// keychain password each time. build-app.sh marks such builds, and they use a fresh secret per launch instead.
/// The cost: a brain left running by a killed app cannot be adopted by the next launch.
public func brainSecretStore(infoDictionary: [String: Any]?) -> SecretStore {
    infoDictionary?["SkydriveSessionSecret"] as? Bool == true ? InMemorySecretStore() : KeychainSecretStore()
}

/// A provider API key in the login Keychain (this device only), one item per provider. Read by the app only when
/// the brain starts or a connection test runs, and handed over stdin. Status checks read attributes, never the key.
public struct ProviderKeyStore: Sendable {
    public static let defaultService = "com.zeus.skydrive.provider"
    public let service: String
    public let account: String
    public init(provider: String, service: String = ProviderKeyStore.defaultService) { account = "\(provider)-api-key"; self.service = service }

    private var base: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] }

    public func load() -> String? {
        var q = base; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    /// Whether a key is saved. Reads attributes only (no secret, no Keychain prompt).
    public var exists: Bool { attributes() != nil }
    /// Masked hint for the UI, e.g. "••••4f2a" (stored as the item's comment when saved; never the key itself).
    public var maskedHint: String? { (attributes()?[kSecAttrComment as String] as? String).map { "••••" + $0 } }

    private func attributes() -> [String: Any]? {
        var q = base; q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? [String: Any]
    }

    /// Saves or replaces the key. Replacing updates the item in place, so a failed update never loses the old key.
    public func save(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8, trimmed.count < 512, !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else { throw SecretStoreError.malformed }
        let attrs: [String: Any] = [kSecValueData as String: Data(trimmed.utf8),
                                    kSecAttrComment as String: String(trimmed.suffix(4)),
                                    kSecAttrLabel as String: "Zeus Skydrive \(account)"]
        var st = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if st == errSecItemNotFound {
            var add = base.merging(attrs) { $1 }
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            st = SecItemAdd(add as CFDictionary, nil)
        }
        guard st == errSecSuccess else { throw SecretStoreError.keychain(st) }
    }
    /// Removes the key from the Keychain. Returns false only if an item existed and couldn't be deleted.
    @discardableResult public func delete() -> Bool {
        let st = SecItemDelete(base as CFDictionary)
        return st == errSecSuccess || st == errSecItemNotFound
    }
}
