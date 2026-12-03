import CryptoKit
import Darwin
import Foundation
import Security

@_silgen_name("flock")
private func journalManagedAuthorityFlock(
    _ descriptor: Int32,
    _ operation: Int32
) -> Int32

public enum JournalManagedAuthorityError: Error, Equatable, Sendable {
    case invalidEvidence
    case invalidRecord
    case unsafeMirror
    case mirrorDisagreement
    case legacyAuthorityConsumed
    case rootMismatch
    case temporarilyUnavailable
}

/// Core-owned verification result used to issue a legacy receipt. All fields
/// are content-free digests, and construction is module-internal so an app
/// caller cannot manufacture verified writer/root evidence.
public struct JournalLegacyAuthorityVerification: Equatable, Sendable {
    public let rootID: JournalRootID
    public let writerRegistryGenerationDigest: String
    public let accountScopeDigest: String
    public let rootFingerprint: String
    public let minimumWriterBuild: Int
    public let writerProtocolVersion: JournalWriterProtocolVersion

    init(
        rootID: JournalRootID,
        writerRegistryGenerationDigest: String,
        accountScopeDigest: String,
        rootFingerprint: String,
        minimumWriterBuild: Int,
        writerProtocolVersion: JournalWriterProtocolVersion
    ) throws {
        let registry = writerRegistryGenerationDigest.lowercased()
        let account = accountScopeDigest.lowercased()
        let fingerprint = rootFingerprint.lowercased()
        guard JournalManagedAuthorityCodec.isDigest(rootID.opaqueValue),
              JournalManagedAuthorityCodec.isDigest(registry),
              JournalManagedAuthorityCodec.isDigest(account),
              JournalManagedAuthorityCodec.isDigest(fingerprint),
              minimumWriterBuild > 0,
              writerProtocolVersion >= .branchSnapshotV4 else {
            throw JournalManagedAuthorityError.invalidEvidence
        }
        self.rootID = rootID
        self.writerRegistryGenerationDigest = registry
        self.accountScopeDigest = account
        self.rootFingerprint = fingerprint
        self.minimumWriterBuild = minimumWriterBuild
        self.writerProtocolVersion = writerProtocolVersion
    }
}

enum JournalLegacyAuthorityRootFingerprint {
    private struct Material: Codable {
        let rootIdentityDigest: String
        let writerRegistryGenerationDigest: String
        let scanGenerationDigest: String
        let branchGenerationDigest: String
        let canonicalEntryCount: Int
        let baselineEntryCount: Int
    }

    static func make(
        rootID: JournalRootID,
        writerRegistryGenerationDigest: String,
        scanGenerationDigest: String,
        branchGenerationDigest: String,
        canonicalEntryCount: Int,
        baselineEntryCount: Int
    ) throws -> String {
        let values = [
            rootID.opaqueValue,
            writerRegistryGenerationDigest,
            scanGenerationDigest,
            branchGenerationDigest,
        ].map { $0.lowercased() }
        guard values.allSatisfy(JournalManagedAuthorityCodec.isDigest),
              canonicalEntryCount >= 0,
              baselineEntryCount >= 0 else {
            throw JournalManagedAuthorityError.invalidEvidence
        }
        return try JournalManagedAuthorityCodec.digest(
            domain: "LocalJournal.LegacyAuthorityRootFingerprint.v1\0",
            value: Material(
                rootIdentityDigest: values[0],
                writerRegistryGenerationDigest: values[1],
                scanGenerationDigest: values[2],
                branchGenerationDigest: values[3],
                canonicalEntryCount: canonicalEntryCount,
                baselineEntryCount: baselineEntryCount
            )
        )
    }
}

/// Content-free proof that the existing file authority was verified for one
/// exact root incarnation, registry generation, account scope, and root
/// fingerprint. It is evidence only in Phase 1; no repository selection reads
/// this receipt yet.
public struct JournalLegacyAuthorityReceipt: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let rootIdentityDigest: String
    public let writerRegistryGenerationDigest: String
    public let accountScopeDigest: String
    public let rootFingerprint: String
    public let minimumWriterBuild: Int
    public let writerProtocolVersion: JournalWriterProtocolVersion
    public let selfDigest: String

    private init(
        schemaVersion: Int,
        rootIdentityDigest: String,
        writerRegistryGenerationDigest: String,
        accountScopeDigest: String,
        rootFingerprint: String,
        minimumWriterBuild: Int,
        writerProtocolVersion: JournalWriterProtocolVersion,
        selfDigest: String
    ) {
        self.schemaVersion = schemaVersion
        self.rootIdentityDigest = rootIdentityDigest
        self.writerRegistryGenerationDigest = writerRegistryGenerationDigest
        self.accountScopeDigest = accountScopeDigest
        self.rootFingerprint = rootFingerprint
        self.minimumWriterBuild = minimumWriterBuild
        self.writerProtocolVersion = writerProtocolVersion
        self.selfDigest = selfDigest
    }

    static func issue(
        from verification: JournalLegacyAuthorityVerification
    ) throws -> Self {
        let material = HashMaterial(
            schemaVersion: currentSchemaVersion,
            rootIdentityDigest: verification.rootID.opaqueValue,
            writerRegistryGenerationDigest:
                verification.writerRegistryGenerationDigest,
            accountScopeDigest: verification.accountScopeDigest,
            rootFingerprint: verification.rootFingerprint,
            minimumWriterBuild: verification.minimumWriterBuild,
            writerProtocolVersion: verification.writerProtocolVersion
        )
        return Self(
            schemaVersion: currentSchemaVersion,
            rootIdentityDigest: material.rootIdentityDigest,
            writerRegistryGenerationDigest:
                material.writerRegistryGenerationDigest,
            accountScopeDigest: material.accountScopeDigest,
            rootFingerprint: material.rootFingerprint,
            minimumWriterBuild: material.minimumWriterBuild,
            writerProtocolVersion: material.writerProtocolVersion,
            selfDigest: try JournalManagedAuthorityCodec.digest(
                domain: "LocalJournal.LegacyAuthorityReceipt.v1\0",
                value: material
            )
        )
    }

    package func validated(for rootID: JournalRootID) throws -> Self {
        guard schemaVersion == Self.currentSchemaVersion,
              rootIdentityDigest == rootID.opaqueValue,
              JournalManagedAuthorityCodec.isDigest(rootIdentityDigest),
              JournalManagedAuthorityCodec.isDigest(
                  writerRegistryGenerationDigest
              ),
              JournalManagedAuthorityCodec.isDigest(accountScopeDigest),
              JournalManagedAuthorityCodec.isDigest(rootFingerprint),
              minimumWriterBuild > 0,
              writerProtocolVersion >= .branchSnapshotV4,
              JournalManagedAuthorityCodec.isDigest(selfDigest) else {
            throw JournalManagedAuthorityError.invalidEvidence
        }
        let material = HashMaterial(
            schemaVersion: schemaVersion,
            rootIdentityDigest: rootIdentityDigest,
            writerRegistryGenerationDigest: writerRegistryGenerationDigest,
            accountScopeDigest: accountScopeDigest,
            rootFingerprint: rootFingerprint,
            minimumWriterBuild: minimumWriterBuild,
            writerProtocolVersion: writerProtocolVersion
        )
        guard selfDigest == (try JournalManagedAuthorityCodec.digest(
            domain: "LocalJournal.LegacyAuthorityReceipt.v1\0",
            value: material
        )) else {
            throw JournalManagedAuthorityError.invalidEvidence
        }
        return self
    }

    private struct HashMaterial: Codable {
        let schemaVersion: Int
        let rootIdentityDigest: String
        let writerRegistryGenerationDigest: String
        let accountScopeDigest: String
        let rootFingerprint: String
        let minimumWriterBuild: Int
        let writerProtocolVersion: JournalWriterProtocolVersion
    }
}

public enum JournalManagedAuthorityHighWaterState:
    Int,
    Codable,
    Comparable,
    Sendable
{
    case legacyFileConfirmed = 1
    case cutoverPreparing = 2
    case managedCommitted = 3

    public static func < (
        lhs: JournalManagedAuthorityHighWaterState,
        rhs: JournalManagedAuthorityHighWaterState
    ) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// One self-hashed record shared by both mirrors. Higher states are reserved
/// for later phases, but their monotonic ordering is frozen now so a stale
/// legacy receipt can never become a separate downgrade token.
public struct JournalManagedAuthorityHighWaterRecord:
    Codable,
    Equatable,
    Sendable
{
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let rootIdentityDigest: String
    public let state: JournalManagedAuthorityHighWaterState
    public let legacyReceipt: JournalLegacyAuthorityReceipt?
    public let managedWitnessDigest: String?
    public let selfDigest: String

    private init(
        schemaVersion: Int,
        rootIdentityDigest: String,
        state: JournalManagedAuthorityHighWaterState,
        legacyReceipt: JournalLegacyAuthorityReceipt?,
        managedWitnessDigest: String?,
        selfDigest: String
    ) {
        self.schemaVersion = schemaVersion
        self.rootIdentityDigest = rootIdentityDigest
        self.state = state
        self.legacyReceipt = legacyReceipt
        self.managedWitnessDigest = managedWitnessDigest
        self.selfDigest = selfDigest
    }

    static func legacy(
        receipt: JournalLegacyAuthorityReceipt,
        rootID: JournalRootID
    ) throws -> Self {
        let receipt = try receipt.validated(for: rootID)
        let material = HashMaterial(
            schemaVersion: currentSchemaVersion,
            rootIdentityDigest: rootID.opaqueValue,
            state: .legacyFileConfirmed,
            legacyReceipt: receipt,
            managedWitnessDigest: nil
        )
        return Self(
            schemaVersion: material.schemaVersion,
            rootIdentityDigest: material.rootIdentityDigest,
            state: material.state,
            legacyReceipt: material.legacyReceipt,
            managedWitnessDigest: nil,
            selfDigest: try JournalManagedAuthorityCodec.digest(
                domain: "LocalJournal.ManagedAuthorityHighWater.v1\0",
                value: material
            )
        )
    }

    static func managed(
        state: JournalManagedAuthorityHighWaterState,
        rootID: JournalRootID,
        legacyReceipt: JournalLegacyAuthorityReceipt?,
        managedWitnessDigest: String
    ) throws -> Self {
        guard state == .cutoverPreparing || state == .managedCommitted,
              JournalManagedAuthorityCodec.isDigest(managedWitnessDigest)
        else {
            throw JournalManagedAuthorityError.invalidRecord
        }
        if let legacyReceipt {
            _ = try legacyReceipt.validated(for: rootID)
        }
        let material = HashMaterial(
            schemaVersion: currentSchemaVersion,
            rootIdentityDigest: rootID.opaqueValue,
            state: state,
            legacyReceipt: legacyReceipt,
            managedWitnessDigest: managedWitnessDigest
        )
        return Self(
            schemaVersion: material.schemaVersion,
            rootIdentityDigest: material.rootIdentityDigest,
            state: material.state,
            legacyReceipt: material.legacyReceipt,
            managedWitnessDigest: material.managedWitnessDigest,
            selfDigest: try JournalManagedAuthorityCodec.digest(
                domain: "LocalJournal.ManagedAuthorityHighWater.v1\0",
                value: material
            )
        )
    }

    package func validated(for rootID: JournalRootID) throws -> Self {
        guard schemaVersion == Self.currentSchemaVersion,
              rootIdentityDigest == rootID.opaqueValue,
              JournalManagedAuthorityCodec.isDigest(rootIdentityDigest),
              JournalManagedAuthorityCodec.isDigest(selfDigest) else {
            throw JournalManagedAuthorityError.invalidRecord
        }
        switch state {
        case .legacyFileConfirmed:
            guard let legacyReceipt, managedWitnessDigest == nil else {
                throw JournalManagedAuthorityError.invalidRecord
            }
            _ = try legacyReceipt.validated(for: rootID)
        case .cutoverPreparing, .managedCommitted:
            guard let managedWitnessDigest,
                  JournalManagedAuthorityCodec.isDigest(managedWitnessDigest)
            else {
                throw JournalManagedAuthorityError.invalidRecord
            }
            if let legacyReceipt {
                _ = try legacyReceipt.validated(for: rootID)
            }
        }
        let material = HashMaterial(
            schemaVersion: schemaVersion,
            rootIdentityDigest: rootIdentityDigest,
            state: state,
            legacyReceipt: legacyReceipt,
            managedWitnessDigest: managedWitnessDigest
        )
        guard selfDigest == (try JournalManagedAuthorityCodec.digest(
            domain: "LocalJournal.ManagedAuthorityHighWater.v1\0",
            value: material
        )) else {
            throw JournalManagedAuthorityError.invalidRecord
        }
        return self
    }

    func canSupersede(_ lower: Self) -> Bool {
        guard state > lower.state,
              rootIdentityDigest == lower.rootIdentityDigest else { return false }
        if let oldReceipt = lower.legacyReceipt {
            guard legacyReceipt == oldReceipt else { return false }
        }
        if let oldWitness = lower.managedWitnessDigest {
            guard managedWitnessDigest == oldWitness else { return false }
        }
        return true
    }

    private struct HashMaterial: Codable {
        let schemaVersion: Int
        let rootIdentityDigest: String
        let state: JournalManagedAuthorityHighWaterState
        let legacyReceipt: JournalLegacyAuthorityReceipt?
        let managedWitnessDigest: String?
    }
}

protocol JournalManagedAuthorityMirror: Sendable {
    func load() throws -> Data?
    func persist(_ data: Data) throws
}

private protocol JournalManagedAuthorityCriticalSection: Sendable {
    func withLock<Value>(_ operation: () throws -> Value) throws -> Value
}

private final class JournalManagedAuthorityProcessLock:
    JournalManagedAuthorityCriticalSection,
    @unchecked Sendable
{
    private static let lock = NSRecursiveLock()

    func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        try Self.lock.withLock(operation)
    }
}

/// Reconciles protected-storage and Keychain mirrors under one lock. A missing
/// mirror is repairable from the other exact record; corrupt or same-level
/// divergent evidence fails closed. A higher compatible state wins and is
/// copied downward, which prevents stale receipt rollback.
package final class JournalManagedAuthorityHighWaterLedger: @unchecked Sendable {
    private let rootID: JournalRootID
    private let protectedStorageMirror: any JournalManagedAuthorityMirror
    private let keychainMirror: any JournalManagedAuthorityMirror
    private let criticalSection: any JournalManagedAuthorityCriticalSection

    var boundRootID: JournalRootID { rootID }

    init(
        rootID: JournalRootID,
        protectedStorageMirror: any JournalManagedAuthorityMirror,
        keychainMirror: any JournalManagedAuthorityMirror
    ) {
        self.rootID = rootID
        self.protectedStorageMirror = protectedStorageMirror
        self.keychainMirror = keychainMirror
        self.criticalSection = JournalManagedAuthorityProcessLock()
    }

    private init(
        rootID: JournalRootID,
        protectedStorageMirror: any JournalManagedAuthorityMirror,
        keychainMirror: any JournalManagedAuthorityMirror,
        criticalSection: any JournalManagedAuthorityCriticalSection
    ) {
        self.rootID = rootID
        self.protectedStorageMirror = protectedStorageMirror
        self.keychainMirror = keychainMirror
        self.criticalSection = criticalSection
    }

    static func production(
        rootID: JournalRootID
    ) throws -> JournalManagedAuthorityHighWaterLedger {
        let supportLocation = try JournalRepositorySupportLocation
            .applicationSupport(for: rootID)
        let supportRoot = try supportLocation.prepare()
        let fileSystem = try POSIXJournalFileSystem(rootURL: supportRoot)
        let lock = try JournalManagedAuthorityFileLock(
            lockFileURL: supportRoot.appendingPathComponent(
                "managed-authority-high-water-v1.lock",
                isDirectory: false
            ),
            fileSystem: fileSystem
        )
        return JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: JournalManagedAuthorityFileMirror(
                url: supportRoot.appendingPathComponent(
                    "managed-authority-high-water-v1.json",
                    isDirectory: false
                ),
                fileSystem: fileSystem
            ),
            keychainMirror: JournalManagedAuthorityKeychainMirror(rootID: rootID),
            criticalSection: lock
        )
    }

    package func load() throws -> JournalManagedAuthorityHighWaterRecord? {
        try criticalSection.withLock { try loadLocked(repairMissing: true) }
    }

    func confirmLegacyAuthority(
        _ verification: JournalLegacyAuthorityVerification
    ) throws -> JournalLegacyAuthorityReceipt {
        guard verification.rootID == rootID else {
            throw JournalManagedAuthorityError.rootMismatch
        }
        return try criticalSection.withLock {
            let receipt = try JournalLegacyAuthorityReceipt.issue(
                from: verification
            )
            if let existing = try loadLocked(repairMissing: true) {
                guard existing.state == .legacyFileConfirmed else {
                    throw JournalManagedAuthorityError.legacyAuthorityConsumed
                }
                guard existing.legacyReceipt == receipt else {
                    throw JournalManagedAuthorityError.mirrorDisagreement
                }
                return receipt
            }

            let record = try JournalManagedAuthorityHighWaterRecord.legacy(
                receipt: receipt,
                rootID: rootID
            )
            let data = try JournalManagedAuthorityCodec.encode(record)
            try protectedStorageMirror.persist(data)
            try keychainMirror.persist(data)
            guard try loadLocked(repairMissing: false) == record else {
                throw JournalManagedAuthorityError.temporarilyUnavailable
            }
            return receipt
        }
    }

    package func advanceManagedAuthority(
        to state: JournalManagedAuthorityHighWaterState,
        witnessDigest: String
    ) throws -> JournalManagedAuthorityHighWaterRecord {
        guard state == .cutoverPreparing || state == .managedCommitted,
              JournalManagedAuthorityCodec.isDigest(witnessDigest) else {
            throw JournalManagedAuthorityError.invalidRecord
        }
        return try criticalSection.withLock {
            guard let existing = try loadLocked(repairMissing: true) else {
                throw JournalManagedAuthorityError.invalidRecord
            }
            if existing.state == state {
                guard existing.managedWitnessDigest == witnessDigest else {
                    throw JournalManagedAuthorityError.mirrorDisagreement
                }
                return existing
            }
            guard state > existing.state else {
                throw JournalManagedAuthorityError.legacyAuthorityConsumed
            }
            let next = try JournalManagedAuthorityHighWaterRecord.managed(
                state: state,
                rootID: rootID,
                legacyReceipt: existing.legacyReceipt,
                managedWitnessDigest: witnessDigest
            )
            guard next.canSupersede(existing) else {
                throw JournalManagedAuthorityError.mirrorDisagreement
            }
            let data = try JournalManagedAuthorityCodec.encode(next)
            try protectedStorageMirror.persist(data)
            try keychainMirror.persist(data)
            guard try loadLocked(repairMissing: false) == next else {
                throw JournalManagedAuthorityError.temporarilyUnavailable
            }
            return next
        }
    }

    private func loadLocked(
        repairMissing: Bool
    ) throws -> JournalManagedAuthorityHighWaterRecord? {
        let protected = try decode(protectedStorageMirror.load())
        let keychain = try decode(keychainMirror.load())
        switch (protected, keychain) {
        case (nil, nil):
            return nil
        case (.some(let record), nil):
            if repairMissing {
                try keychainMirror.persist(
                    JournalManagedAuthorityCodec.encode(record)
                )
            }
            return record
        case (nil, .some(let record)):
            if repairMissing {
                try protectedStorageMirror.persist(
                    JournalManagedAuthorityCodec.encode(record)
                )
            }
            return record
        case (.some(let first), .some(let second)):
            if first == second { return first }
            let higher: JournalManagedAuthorityHighWaterRecord
            let lower: JournalManagedAuthorityHighWaterRecord
            let staleMirror: any JournalManagedAuthorityMirror
            if first.state > second.state {
                higher = first
                lower = second
                staleMirror = keychainMirror
            } else if second.state > first.state {
                higher = second
                lower = first
                staleMirror = protectedStorageMirror
            } else {
                throw JournalManagedAuthorityError.mirrorDisagreement
            }
            guard higher.canSupersede(lower) else {
                throw JournalManagedAuthorityError.mirrorDisagreement
            }
            if repairMissing {
                try staleMirror.persist(
                    JournalManagedAuthorityCodec.encode(higher)
                )
            }
            return higher
        }
    }

    private func decode(
        _ data: Data?
    ) throws -> JournalManagedAuthorityHighWaterRecord? {
        guard let data else { return nil }
        guard !data.isEmpty, data.count <= 128 * 1_024 else {
            throw JournalManagedAuthorityError.invalidRecord
        }
        let record: JournalManagedAuthorityHighWaterRecord
        do {
            record = try JournalManagedAuthorityCodec.decode(data)
        } catch {
            throw JournalManagedAuthorityError.invalidRecord
        }
        let validated = try record.validated(for: rootID)
        guard try JournalManagedAuthorityCodec.encode(validated) == data else {
            throw JournalManagedAuthorityError.invalidRecord
        }
        return validated
    }
}

private enum JournalManagedAuthorityCodec {
    static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }

    static func digest<Value: Encodable>(
        domain: String,
        value: Value
    ) throws -> String {
        var material = Data(domain.utf8)
        material.append(try encode(value))
        return SHA256.hash(data: material).map {
            String(format: "%02x", $0)
        }.joined()
    }

    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func decode<Value: Decodable>(_ data: Data) throws -> Value {
        try JSONDecoder().decode(Value.self, from: data)
    }
}

private struct JournalManagedAuthorityFileMirror:
    JournalManagedAuthorityMirror,
    Sendable
{
    private let url: URL
    private let fileSystem: POSIXJournalFileSystem

    init(url: URL, fileSystem: POSIXJournalFileSystem) {
        self.url = url
        self.fileSystem = fileSystem
    }

    func load() throws -> Data? {
        switch try fileSystem.itemType(at: url) {
        case .missing:
            return nil
        case .regularFile:
            return try fileSystem.readRegularFile(
                at: url,
                maximumBytes: 128 * 1_024
            )
        default:
            throw JournalManagedAuthorityError.unsafeMirror
        }
    }

    func persist(_ data: Data) throws {
        guard !data.isEmpty, data.count <= 128 * 1_024 else {
            throw JournalManagedAuthorityError.invalidRecord
        }
        let parent = url.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(
            ".managed-authority-\(UUID().uuidString.lowercased()).tmp",
            isDirectory: false
        )
        try fileSystem.writeNewRegularFile(data, to: temporary)
        do {
            try fileSystem.moveReplacingRegularFile(at: temporary, to: url)
            try fileSystem.synchronizeDirectory(at: parent)
        } catch {
            if (try? fileSystem.itemType(at: temporary)) == .regularFile {
                try? fileSystem.removeRegularFile(at: temporary)
                try? fileSystem.synchronizeDirectory(at: parent)
            }
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }
        guard try load() == data else {
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }
    }
}

private struct JournalManagedAuthorityKeychainMirror:
    JournalManagedAuthorityMirror,
    Sendable
{
    private static let service =
        "app.localjournal.LocalJournal.managed-authority-high-water-v1"
    private let account: String

    init(rootID: JournalRootID) {
        account = rootID.opaqueValue
    }

    func load() throws -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = result as? Data,
              !data.isEmpty,
              data.count <= 128 * 1_024 else {
            throw JournalManagedAuthorityError.unsafeMirror
        }
        return data
    }

    func persist(_ data: Data) throws {
        guard !data.isEmpty, data.count <= 128 * 1_024 else {
            throw JournalManagedAuthorityError.invalidRecord
        }
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(
            baseQuery as CFDictionary,
            update as CFDictionary
        )
        if status == errSecItemNotFound {
            var add = baseQuery
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(
                    baseQuery as CFDictionary,
                    update as CFDictionary
                )
            }
        }
        guard status == errSecSuccess, try load() == data else {
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}

final class JournalManagedAuthorityFileLock:
    JournalManagedAuthorityCriticalSection,
    @unchecked Sendable
{
    private static let processLock = NSRecursiveLock()

    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64

        init(_ information: stat) {
            device = UInt64(bitPattern: Int64(information.st_dev))
            inode = UInt64(information.st_ino)
        }
    }

    private let descriptor: Int32
    private let ownerPID: Int32
    private let lockFileURL: URL
    private let fileSystem: POSIXJournalFileSystem
    private let expectedIdentity: FileIdentity
    private let afterPrelockValidation: @Sendable () -> Void

    init(
        lockFileURL: URL,
        fileSystem: POSIXJournalFileSystem,
        afterPrelockValidation: @escaping @Sendable () -> Void = {}
    ) throws {
        switch try fileSystem.itemType(at: lockFileURL) {
        case .missing:
            do {
                try fileSystem.writeNewRegularFile(Data([0]), to: lockFileURL)
                try fileSystem.synchronizeDirectory(
                    at: lockFileURL.deletingLastPathComponent()
                )
            } catch {
                guard try fileSystem.itemType(at: lockFileURL) == .regularFile else {
                    throw JournalManagedAuthorityError.temporarilyUnavailable
                }
            }
        case .regularFile:
            break
        default:
            throw JournalManagedAuthorityError.unsafeMirror
        }
        let opened = lockFileURL.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDWR | O_CLOEXEC | O_NOFOLLOW) } ?? -1
        }
        guard opened >= 0 else {
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }
        var descriptorInformation = stat()
        var pathInformation = stat()
        let pathStatus = lockFileURL.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.lstat($0, &pathInformation) } ?? -1
        }
        guard Darwin.fstat(opened, &descriptorInformation) == 0,
              pathStatus == 0,
              (descriptorInformation.st_mode & S_IFMT) == S_IFREG,
              (pathInformation.st_mode & S_IFMT) == S_IFREG,
              descriptorInformation.st_nlink == 1,
              pathInformation.st_nlink == 1,
              FileIdentity(descriptorInformation) == FileIdentity(pathInformation)
        else {
            _ = Darwin.close(opened)
            throw JournalManagedAuthorityError.unsafeMirror
        }
        descriptor = opened
        ownerPID = getpid()
        self.lockFileURL = lockFileURL
        self.fileSystem = fileSystem
        expectedIdentity = FileIdentity(descriptorInformation)
        self.afterPrelockValidation = afterPrelockValidation
    }

    deinit {
        _ = Darwin.close(descriptor)
    }

    func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        guard getpid() == ownerPID else {
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }
        return try Self.processLock.withLock {
            try validateAnchor()
            afterPrelockValidation()
            try perform(LOCK_EX)
            let result: Result<Value, Error>
            do {
                try validateAnchor()
                result = Result { try operation() }
            } catch {
                result = .failure(error)
            }
            do {
                try perform(LOCK_UN)
            } catch {
                throw JournalManagedAuthorityError.temporarilyUnavailable
            }
            try validateAnchor()
            return try result.get()
        }
    }

    private func perform(_ operation: Int32) throws {
        while journalManagedAuthorityFlock(descriptor, operation) != 0 {
            if errno == EINTR { continue }
            throw JournalManagedAuthorityError.temporarilyUnavailable
        }
    }

    private func validateAnchor() throws {
        var descriptorInformation = stat()
        var pathInformation = stat()
        let pathStatus = lockFileURL.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.lstat($0, &pathInformation) } ?? -1
        }
        guard Darwin.fstat(descriptor, &descriptorInformation) == 0,
              pathStatus == 0,
              (descriptorInformation.st_mode & S_IFMT) == S_IFREG,
              (pathInformation.st_mode & S_IFMT) == S_IFREG,
              descriptorInformation.st_nlink == 1,
              pathInformation.st_nlink == 1,
              FileIdentity(descriptorInformation) == expectedIdentity,
              FileIdentity(pathInformation) == expectedIdentity,
              (try? fileSystem.itemType(at: lockFileURL)) == .regularFile else {
            throw JournalManagedAuthorityError.unsafeMirror
        }
    }
}
