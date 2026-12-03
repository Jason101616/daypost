import CloudKit
import CryptoKit
import Foundation
import LocalJournalCore

public enum CloudKitRecordCodecError: Error, Equatable, Sendable {
    case invalidAddressingKeyLength
    case payloadTooLarge(advertisedByteCount: Int, limit: Int)
    case malformedRequiredField(String)
    case unknownRecordType(String)
}

public struct CloudKitRecordMaterial: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    public let component: SyncComponentID
    public let opaqueRecordName: String
    public let payload: Data

    public init(
        component: SyncComponentID,
        opaqueRecordName: String,
        payload: Data
    ) throws {
        guard !opaqueRecordName.isEmpty, opaqueRecordName.utf8.count <= 255,
              opaqueRecordName.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
              }) else {
            throw CloudKitRecordCodecError.malformedRequiredField(
                "opaqueRecordName"
            )
        }
        self.component = component
        self.opaqueRecordName = opaqueRecordName
        self.payload = payload
    }

    public var description: String {
        "CloudKitRecordMaterial(kind: \(component.kind.rawValue), bytes: \(payload.count))"
    }

    public var debugDescription: String { description }
}

public enum CloudKitRecordQuarantineReason: Equatable, Sendable {
    case zoneMismatch
    case unsupportedRequiredSchemaVersion(Int)
    case payloadTooLarge(advertisedByteCount: Int, limit: Int)
    case payloadByteCountMismatch(advertised: Int, actual: Int)
    case payloadDigestMismatch
    case malformedRequiredField(String)
    case logicalDigestMismatch
}

public enum CloudKitRecordDecodeResult: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    case decoded(CloudKitRecordMaterial)
    case quarantined(CloudKitRecordQuarantineReason)

    public var description: String {
        switch self {
        case .decoded(let material):
            return "CloudKitRecordDecodeResult.decoded(\(material))"
        case .quarantined(let reason):
            return "CloudKitRecordDecodeResult.quarantined(\(reason))"
        }
    }

    public var debugDescription: String { description }
}

/// Pure CKRecord/value codec. It constructs no container or database and does
/// not perform a service operation.
public struct CloudKitRecordCodec: Sendable {
    public static let currentSchemaVersion = 1
    public static let managedZoneName = "LocalJournalManagedV1"

    public let maximumPayloadByteCount: Int
    private let authorizedZoneName: String

    public init(maximumPayloadByteCount: Int) {
        precondition(maximumPayloadByteCount >= 0)
        self.maximumPayloadByteCount = maximumPayloadByteCount
        self.authorizedZoneName = Self.managedZoneName
    }

    /// Non-product support may bind a codec to a guard-validated zone without
    /// exposing arbitrary zone selection through the public production API.
    @_spi(CloudKitInternalSupport)
    public init(
        maximumPayloadByteCount: Int,
        authorizedZoneName: String
    ) {
        precondition(maximumPayloadByteCount >= 0)
        precondition(!authorizedZoneName.isEmpty)
        self.maximumPayloadByteCount = maximumPayloadByteCount
        self.authorizedZoneName = authorizedZoneName
    }

    public static func recordType(
        for kind: SyncComponentKind
    ) throws -> String {
        switch kind {
        case .namespace: return "LJNamespaceV1"
        case .operationRoot: return "LJOperationV1"
        case .operationPage: return "LJOperationPageV1"
        case .eventEnvelope: return "LJEventEnvelopeV1"
        case .eventChunk: return "LJEventChunkV1"
        case .ancestorStub: return "LJRedactedEventStubV1"
        case .purgeRoot: return "LJPurgeFenceV1"
        case .purgePage: return "LJPurgeFencePageV1"
        case .textManifest: return "LJRedactionManifestV1"
        case .mediaManifest: return "LJMediaManifestV1"
        case .mediaBlob: return "LJMediaBlobV1"
        }
    }

    public func encode(_ material: CloudKitRecordMaterial) throws -> CKRecord {
        guard material.payload.count <= maximumPayloadByteCount else {
            throw CloudKitRecordCodecError.payloadTooLarge(
                advertisedByteCount: material.payload.count,
                limit: maximumPayloadByteCount
            )
        }

        let zoneID = CKRecordZone.ID(
            zoneName: authorizedZoneName,
            ownerName: CKCurrentUserDefaultName
        )
        let recordID = CKRecord.ID(
            recordName: material.opaqueRecordName,
            zoneID: zoneID
        )
        let record = CKRecord(
            recordType: try Self.recordType(for: material.component.kind),
            recordID: recordID
        )
        record["schemaVersion"] = NSNumber(value: Self.currentSchemaVersion)
        record["payloadByteCount"] = NSNumber(value: material.payload.count)
        record.encryptedValues["logicalDigest"] =
            material.component.logicalDigest as CKRecordValue
        record.encryptedValues["payload"] = material.payload as CKRecordValue
        record.encryptedValues["payloadSHA256"] =
            Self.sha256Hex(material.payload) as CKRecordValue
        return record
    }

    public func decode(_ record: CKRecord) throws -> CloudKitRecordDecodeResult {
        guard record.recordID.zoneID.zoneName == authorizedZoneName,
              record.recordID.zoneID.ownerName == CKCurrentUserDefaultName else {
            return .quarantined(.zoneMismatch)
        }
        guard let schemaNumber = record["schemaVersion"] as? NSNumber else {
            return .quarantined(.malformedRequiredField("schemaVersion"))
        }
        let schemaVersion = schemaNumber.intValue
        guard schemaVersion == Self.currentSchemaVersion else {
            return .quarantined(
                .unsupportedRequiredSchemaVersion(schemaVersion)
            )
        }

        guard let countNumber = record["payloadByteCount"] as? NSNumber else {
            return .quarantined(.malformedRequiredField("payloadByteCount"))
        }
        let advertisedByteCount = countNumber.intValue
        guard advertisedByteCount >= 0 else {
            return .quarantined(.malformedRequiredField("payloadByteCount"))
        }
        guard advertisedByteCount <= maximumPayloadByteCount else {
            return .quarantined(
                .payloadTooLarge(
                    advertisedByteCount: advertisedByteCount,
                    limit: maximumPayloadByteCount
                )
            )
        }

        guard let payload = record.encryptedValues["payload"] as? Data else {
            return .quarantined(.malformedRequiredField("payload"))
        }
        guard payload.count == advertisedByteCount else {
            return .quarantined(
                .payloadByteCountMismatch(
                    advertised: advertisedByteCount,
                    actual: payload.count
                )
            )
        }
        guard payload.count <= maximumPayloadByteCount else {
            return .quarantined(
                .payloadTooLarge(
                    advertisedByteCount: payload.count,
                    limit: maximumPayloadByteCount
                )
            )
        }
        guard let payloadDigest =
                record.encryptedValues["payloadSHA256"] as? String,
              payloadDigest == Self.sha256Hex(payload) else {
            return .quarantined(.payloadDigestMismatch)
        }
        guard let logicalDigest =
                record.encryptedValues["logicalDigest"] as? String else {
            return .quarantined(.malformedRequiredField("logicalDigest"))
        }

        let kind = try Self.componentKind(for: record.recordType)
        let component: SyncComponentID
        do {
            component = try SyncComponentID(
                kind: kind,
                logicalDigest: logicalDigest
            )
        } catch {
            return .quarantined(.malformedRequiredField("logicalDigest"))
        }

        let material: CloudKitRecordMaterial
        do {
            material = try CloudKitRecordMaterial(
                component: component,
                opaqueRecordName: record.recordID.recordName,
                payload: payload
            )
        } catch {
            return .quarantined(.malformedRequiredField("recordName"))
        }
        return .decoded(material)
    }

    private static func componentKind(
        for recordType: String
    ) throws -> SyncComponentKind {
        for kind in SyncComponentKind.allCases {
            if try Self.recordType(for: kind) == recordType {
                return kind
            }
        }
        throw CloudKitRecordCodecError.unknownRecordType(recordType)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Derives content-free CloudKit record names from the namespace-owned
/// addressing key. Logical digests never appear in record metadata.
public struct CloudKitRecordNameCodec: Sendable {
    public static let addressingKeyByteCount = 32

    private let addressingKey: Data

    public init(addressingKey: Data) throws {
        guard addressingKey.count == Self.addressingKeyByteCount else {
            throw CloudKitRecordCodecError.invalidAddressingKeyLength
        }
        self.addressingKey = addressingKey
    }

    public func recordName(for component: SyncComponentID) throws -> String {
        var authenticatedInput = Data(
            "LocalJournal.CloudKit.RecordAddress.v1".utf8
        )
        authenticatedInput.append(0)
        authenticatedInput.append(contentsOf: component.kind.rawValue.utf8)
        authenticatedInput.append(0)
        authenticatedInput.append(Self.decodeHex(component.logicalDigest))

        let authenticationCode = HMAC<SHA256>.authenticationCode(
            for: authenticatedInput,
            using: SymmetricKey(data: addressingKey)
        )
        return "lj1_" + Self.base32(Data(authenticationCode))
    }

    private static func decodeHex(_ value: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            bytes.append(UInt8(value[index..<next], radix: 16)!)
            index = next
        }
        return Data(bytes)
    }

    private static func base32(_ data: Data) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
        var output: [UInt8] = []
        output.reserveCapacity((data.count * 8 + 4) / 5)
        var buffer: UInt32 = 0
        var bufferedBits = 0

        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bufferedBits += 8
            while bufferedBits >= 5 {
                bufferedBits -= 5
                let index = Int((buffer >> UInt32(bufferedBits)) & 0x1f)
                output.append(alphabet[index])
            }
            if bufferedBits == 0 {
                buffer = 0
            } else {
                buffer &= (1 << UInt32(bufferedBits)) - 1
            }
        }
        if bufferedBits > 0 {
            let index = Int((buffer << UInt32(5 - bufferedBits)) & 0x1f)
            output.append(alphabet[index])
        }
        return String(decoding: output, as: UTF8.self)
    }
}
