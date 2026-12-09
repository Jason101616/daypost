// The Assistant's secrets (the mail app password) in the Keychain, and the
// Assistant engine re-exported for the app. Engine and tools live in
// ThirdParty/OpenMinis; the switches and the account live in the app.
import Foundation
import Security
@_exported import OpenMinisProviders

/// Generic passwords for the Assistant, readable after first unlock, never
/// synced to iCloud Keychain.
public struct AssistantSecretStore: Sendable {
    public struct Missing: LocalizedError {
        public init() {}
        public var errorDescription: String? { "No mail password is saved. Add the account again in Me › AI › Assistant." }
    }

    private let service: String
    private let memory: Memory?

    public init(service: String = "\(Bundle.main.bundleIdentifier ?? "LocalJournal").assistant") {
        self.service = service
        memory = nil
    }

    public static func inMemory() -> AssistantSecretStore { AssistantSecretStore(memory: Memory()) }

    private init(memory: Memory) {
        service = ""
        self.memory = memory
    }

    final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String] = [:]
        func get(_ key: String) -> String? { lock.withLock { values[key] } }
        func set(_ value: String?, _ key: String) { lock.withLock { values[key] = value } }
    }

    public func read(_ account: String) -> String? {
        if let memory { return memory.get(account) }
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func save(_ value: String, _ account: String) throws {
        if let memory { return memory.set(value, account) }
        let query = base(account)
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    public func remove(_ account: String) throws {
        if let memory { return memory.set(nil, account) }
        let status = SecItemDelete(base(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private func base(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}
