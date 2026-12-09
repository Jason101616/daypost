// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/Agent/Backup/BackupFormat.swift
//
// [Daypost] The manifest, as upstream. The format name and file extension are
// Daypost's own (its package holds Daypost's folders, not upstream's
// records), upstream's category enum, file index and record types are left
// out; AssistantBackup defines Daypost's categories.
import Foundation

/// On-the-wire types for the `.minisbak` backup package.
///
/// Spec: `docs/backup-restore-design.md` §2 / §2.1. Everything in this file is
/// the FORMAT, deliberately kept free of any read-side dependency so the
/// importer (a later stage) can link the same declarations.
///
/// Two rules from §2.2 that shape every type here:
///   - Unknown fields are ignored, missing fields get defaults. So every
///     decodable field that isn't structurally required is `Optional` or has a
///     default; there are no "must exist" assertions anywhere in this file.
///   - Records carry `t` (type) and `v` (record version) so a reader can
///     dispatch by type and migrate per record.
enum BackupFormat {
    /// [Daypost] Format major version. A reader that doesn't recognise it must
    /// refuse the package and tell the user to update — never attempt a
    /// best-effort parse.
    static let current = "daypostbak/1"

    /// File extension registered to the app for "open to import".
    static let fileExtension = "daypostbak"
}

// MARK: - Manifest

/// `manifest.json` — ALWAYS plaintext, even in an encrypted package (§2.1), so
/// the user can see what a package holds before being asked for a passphrase.
struct BackupManifest: Codable {
    var format: String = BackupFormat.current
    var createdAt: Date
    /// Data cut-off for this package (review S7 / snapshot task): nothing
    /// modified after this instant is included. Optional so a package written
    /// by an older build still decodes — nil simply means "not recorded".
    var snapshotAt: Date?
    var app: AppInfo
    /// Display-only. Deliberately NOT the deviceId — that identifier is on the
    /// never-backup list (§3.1) because restoring it makes two devices fight
    /// over one CloudKit zone.
    var deviceName: String
    var backupId: String
    var categories: [String: CategoryStat]
    var limits: Limits
    /// Absent on unencrypted packages (stage 1 always omits it).
    var encryption: Encryption?
    /// Path → SHA-256 of the bytes as stored in the package. On an encrypted
    /// package that is the CIPHERTEXT hash, so integrity can be checked before
    /// the passphrase is known (§5.3).
    var integrity: [String: String]
    var manifestMac: String?

    /// [review S2] snake_case on the wire, matching the design doc's §2.1
    /// contract — that document is what the Android implementation will be
    /// written against, and §5.4 explicitly forbids inventing a second format.
    /// The shipped code was emitting camelCase, which would have made every
    /// package mutually unreadable across platforms. Changed now because the
    /// field names are sealed by `manifest_mac`: once a real user holds a
    /// package, renaming a key invalidates its MAC.
    enum CodingKeys: String, CodingKey {
        case format
        case createdAt = "created_at"
        case snapshotAt = "snapshot_at"
        case app
        case deviceName = "device_name"
        case backupId = "backup_id"
        case categories
        case limits
        case encryption
        case integrity
        case manifestMac = "manifest_mac"
    }

    /// [review S1] Hand-written so the tolerance §2.2 rule 2 promises is real.
    ///
    /// Swift's SYNTHESIZED Decodable ignores struct default values and throws
    /// `keyNotFound` for any missing non-optional key — verified. The previous
    /// code therefore rejected an entire package if a writer omitted, say,
    /// `limits.skipped_files`, while this file's own comment claimed missing
    /// fields got defaults. Only `format` is genuinely required; everything
    /// else falls back so an older or newer same-major writer still imports.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? BackupFormat.current
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        snapshotAt = try c.decodeIfPresent(Date.self, forKey: .snapshotAt)
        app = try c.decodeIfPresent(AppInfo.self, forKey: .app)
            ?? AppInfo(platform: "unknown", version: "?", build: "?")
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? "Unknown device"
        backupId = try c.decodeIfPresent(String.self, forKey: .backupId) ?? UUID().uuidString
        categories = try c.decodeIfPresent([String: CategoryStat].self, forKey: .categories) ?? [:]
        limits = try c.decodeIfPresent(Limits.self, forKey: .limits) ?? .unlimited
        encryption = try c.decodeIfPresent(Encryption.self, forKey: .encryption)
        integrity = try c.decodeIfPresent([String: String].self, forKey: .integrity) ?? [:]
        manifestMac = try c.decodeIfPresent(String.self, forKey: .manifestMac)
    }

    init(createdAt: Date, app: AppInfo, deviceName: String, backupId: String,
         categories: [String: CategoryStat], limits: Limits,
         encryption: Encryption?, integrity: [String: String], manifestMac: String?,
         snapshotAt: Date? = nil) {
        self.createdAt = createdAt
        self.snapshotAt = snapshotAt
        self.app = app
        self.deviceName = deviceName
        self.backupId = backupId
        self.categories = categories
        self.limits = limits
        self.encryption = encryption
        self.integrity = integrity
        self.manifestMac = manifestMac
    }

    struct AppInfo: Codable {
        var platform: String
        var version: String
        var build: String

        init(platform: String, version: String, build: String) {
            self.platform = platform; self.version = version; self.build = build
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? "unknown"
            version = try c.decodeIfPresent(String.self, forKey: .version) ?? "?"
            build = try c.decodeIfPresent(String.self, forKey: .build) ?? "?"
        }
    }

    /// Per-category counters shown in the picker before anything is decrypted.
    struct CategoryStat: Codable {
        var entries: Int
        var bytes: Int64
        var encrypted: Bool
        /// Chats only: split the single `entries` number so the UI can say
        /// "342 messages + 1204 files" (§2.1).
        var messages: Int?
        var files: Int?
        /// Providers only: user-authored thinking rules travelling in the same
        /// category, counted SEPARATELY rather than folded into `entries`.
        ///
        /// [T-backup-category-counts] `entries` is the count in the unit the
        /// user thinks in — provider instances here — so adding rules to it
        /// made "8 providers + 1 rule" render as "9 providers". Optional so a
        /// package written before this field existed still decodes; the UI
        /// simply omits the detail. Matches Android's `thinking_rules`
        /// (acab8c732), and a reader that does not know the key ignores it.
        var thinkingRules: Int?
        /// Providers only: false marks a "shared copy" with credentials
        /// stripped, so the importer can warn up front (§3.3).
        var includesCredentials: Bool?

        enum CodingKeys: String, CodingKey {
            case entries, bytes, encrypted, messages, files
            case thinkingRules = "thinking_rules"
            case includesCredentials = "includes_credentials"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            entries = try c.decodeIfPresent(Int.self, forKey: .entries) ?? 0
            bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
            encrypted = try c.decodeIfPresent(Bool.self, forKey: .encrypted) ?? false
            messages = try c.decodeIfPresent(Int.self, forKey: .messages)
            files = try c.decodeIfPresent(Int.self, forKey: .files)
            thinkingRules = try c.decodeIfPresent(Int.self, forKey: .thinkingRules)
            includesCredentials = try c.decodeIfPresent(Bool.self, forKey: .includesCredentials)
        }

        init(entries: Int, bytes: Int64, encrypted: Bool,
             messages: Int? = nil, files: Int? = nil, thinkingRules: Int? = nil,
             includesCredentials: Bool? = nil) {
            self.entries = entries
            self.bytes = bytes
            self.encrypted = encrypted
            self.messages = messages
            self.files = files
            self.thinkingRules = thinkingRules
            self.includesCredentials = includesCredentials
        }
    }

    /// §3.4. `maxFileBytes == nil` means unlimited, which is the DEFAULT —
    /// unlike iCloud, which ships a finite cap. Rationale in the design doc:
    /// this is a user-initiated migration package, so silently dropping files
    /// would create exactly the "thought it was backed up, it wasn't" gap a
    /// backup must never have.
    struct Limits: Codable {
        var maxFileBytes: Int64?
        var skippedFiles: Int
        var skippedBytes: Int64

        enum CodingKeys: String, CodingKey {
            case maxFileBytes = "max_file_bytes"
            case skippedFiles = "skipped_files"
            case skippedBytes = "skipped_bytes"
        }

        init(maxFileBytes: Int64?, skippedFiles: Int, skippedBytes: Int64) {
            self.maxFileBytes = maxFileBytes
            self.skippedFiles = skippedFiles
            self.skippedBytes = skippedBytes
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            maxFileBytes = try c.decodeIfPresent(Int64.self, forKey: .maxFileBytes)
            skippedFiles = try c.decodeIfPresent(Int.self, forKey: .skippedFiles) ?? 0
            skippedBytes = try c.decodeIfPresent(Int64.self, forKey: .skippedBytes) ?? 0
        }

        static let unlimited = Limits(maxFileBytes: nil, skippedFiles: 0, skippedBytes: 0)
    }

    struct Encryption: Codable {
        var scheme: String
        var kdf: KDF
        var verifier: String

        struct KDF: Codable {
            var alg: String
            var mKib: Int?
            var t: Int?
            var p: Int?
            var iterations: Int?
            var salt: String

            enum CodingKeys: String, CodingKey {
                case alg, t, p, iterations, salt
                case mKib = "m_kib"
            }

            init(alg: String, mKib: Int?, t: Int?, p: Int?, iterations: Int?, salt: String) {
                self.alg = alg; self.mKib = mKib; self.t = t
                self.p = p; self.iterations = iterations; self.salt = salt
            }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                // `alg` and `salt` genuinely have no safe default — a wrong
                // guess would derive the wrong key and surface as "wrong
                // passphrase", so these stay required.
                alg = try c.decode(String.self, forKey: .alg)
                salt = try c.decode(String.self, forKey: .salt)
                mKib = try c.decodeIfPresent(Int.self, forKey: .mKib)
                t = try c.decodeIfPresent(Int.self, forKey: .t)
                p = try c.decodeIfPresent(Int.self, forKey: .p)
                iterations = try c.decodeIfPresent(Int.self, forKey: .iterations)
            }
        }
    }
}

// MARK: - Errors

enum BackupError: LocalizedError {
    case stagingFailed(String)
    case writeFailed(String, underlying: Error?)
    case archiveFailed(Error?)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .stagingFailed(let m): return "Backup staging failed: \(m)"
        case .writeFailed(let m, let e):
            return "Backup write failed: \(m)" + (e.map { " (\($0.localizedDescription))" } ?? "")
        case .archiveFailed(let e):
            return "Backup archive failed" + (e.map { ": \($0.localizedDescription)" } ?? "")
        case .cancelled: return "Backup cancelled"
        }
    }
}
