import CryptoKit
import Foundation

enum JournalManagedLegacyIngressDisposition: Equatable, Sendable {
    case unchanged
    case quarantinedDivergence
    case blockedUnreadable
}

/// Content-free, read-only diagnostic candidate. It never grants repository
/// authority and never allows bytes from an old root to overwrite managed
/// heads automatically.
struct JournalManagedLegacyIngressCandidate: Equatable, Sendable {
    let disposition: JournalManagedLegacyIngressDisposition
    let observedFingerprint: String?
    let frozenFingerprint: String
    let isReadOnly: Bool
    let allowsAutomaticImport: Bool

    init(
        disposition: JournalManagedLegacyIngressDisposition,
        observedFingerprint: String?,
        frozenFingerprint: String
    ) {
        self.disposition = disposition
        self.observedFingerprint = observedFingerprint
        self.frozenFingerprint = frozenFingerprint
        self.isReadOnly = true
        self.allowsAutomaticImport = false
    }
}

enum JournalManagedLegacyIngress {
    static func inspectReadOnly(
        legacyAuthorityRootURL: URL,
        frozenFingerprint: String,
        fileManager: FileManager = .default
    ) -> JournalManagedLegacyIngressCandidate {
        guard isDigest(frozenFingerprint),
              let fingerprint = try? fingerprintReadOnly(
                legacyAuthorityRootURL,
                fileManager: fileManager
              ) else {
            return JournalManagedLegacyIngressCandidate(
                disposition: .blockedUnreadable,
                observedFingerprint: nil,
                frozenFingerprint: frozenFingerprint
            )
        }
        return JournalManagedLegacyIngressCandidate(
            disposition: fingerprint == frozenFingerprint
                ? .unchanged
                : .quarantinedDivergence,
            observedFingerprint: fingerprint,
            frozenFingerprint: frozenFingerprint
        )
    }

    private static func fingerprintReadOnly(
        _ rootURL: URL,
        fileManager: FileManager
    ) throws -> String {
        let root = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(
            atPath: root.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue,
        let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            ],
            options: [.skipsHiddenFiles]
        ) else {
            throw JournalManagedLegacyIngressError.unreadable
        }
        var records: [(String, Data)] = []
        while let url = enumerator.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey,
            ])
            guard values.isSymbolicLink != true else {
                throw JournalManagedLegacyIngressError.unreadable
            }
            guard values.isRegularFile == true else { continue }
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            guard isStrictDescendant(resolved, of: root) else {
                throw JournalManagedLegacyIngressError.unreadable
            }
            let relative = String(resolved.path.dropFirst(root.path.count + 1))
            records.append((relative, try Data(contentsOf: resolved)))
        }
        records.sort { $0.0 < $1.0 }
        var hash = SHA256()
        hash.update(data: Data("LocalJournal.ManagedLegacyIngress.v1\0".utf8))
        for (relative, bytes) in records {
            append(Data(relative.utf8), to: &hash)
            append(bytes, to: &hash)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func append(_ data: Data, to hash: inout SHA256) {
        var count = UInt64(data.count).bigEndian
        withUnsafeBytes(of: &count) {
            hash.update(data: Data($0))
        }
        hash.update(data: data)
    }

    private static func isStrictDescendant(_ child: URL, of parent: URL) -> Bool {
        let prefix = parent.path.hasSuffix("/")
            ? parent.path
            : parent.path + "/"
        return child.path.hasPrefix(prefix) && child.path != parent.path
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }
}

private enum JournalManagedLegacyIngressError: Error {
    case unreadable
}
