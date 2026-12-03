import Foundation
import Security

public enum DiaryAIKeyStoreError: Error, Equatable {
    case keychain(OSStatus)
}

/// The user's provider keys. The Keychain is the only place a key is ever
/// written: items stay on this device (no iCloud Keychain, no backups to
/// another device).
public struct DiaryAIKeyStore: Sendable {
    private let service: String
    private let memory: MemoryKeys?

    public init(service: String = "\(Bundle.main.bundleIdentifier ?? "LocalJournal").diary-ai-key") {
        self.service = service
        memory = nil
    }

    /// Keeps keys in this process only and never touches the Keychain, for
    /// test builds whose host has no Keychain access.
    public static func inMemory() -> DiaryAIKeyStore { DiaryAIKeyStore(memory: MemoryKeys()) }

    private init(memory: MemoryKeys) {
        service = ""
        self.memory = memory
    }

    private final class MemoryKeys: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [String: String] = [:]
        func get(_ account: String) -> String? { lock.withLock { keys[account] } }
        func set(_ key: String?, _ account: String) { lock.withLock { keys[account] = key } }
    }

    /// A key belongs to the address it was typed for, so a provider's key is
    /// never sent to a relay, nor a relay's to the provider. Nil means the
    /// provider's own address.
    public static func scope(provider: DiaryAIProvider, baseURL: URL?) -> String? {
        guard let host = baseURL?.host()?.lowercased(), host != provider.officialBaseURL?.host() else { return nil }
        return baseURL?.port.map { "\(host):\($0)" } ?? host
    }

    private static func account(_ provider: DiaryAIProvider, _ scope: String?) -> String {
        scope.map { "\(provider.rawValue)@\($0)" } ?? provider.rawValue
    }

    public func key(for provider: DiaryAIProvider, scope: String? = nil) -> String? {
        let account = Self.account(provider, scope)
        if let memory { return memory.get(account) }
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty
        else { return nil }
        return key
    }

    public func save(_ key: String, for provider: DiaryAIProvider, scope: String? = nil) throws {
        let account = Self.account(provider, scope)
        if let memory { return memory.set(key, account) }
        let query = baseQuery(account)
        let value: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(value) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw DiaryAIKeyStoreError.keychain(status) }
    }

    public func removeKey(for provider: DiaryAIProvider, scope: String? = nil) throws {
        let account = Self.account(provider, scope)
        if let memory { return memory.set(nil, account) }
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DiaryAIKeyStoreError.keychain(status)
        }
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
