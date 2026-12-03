import Foundation

/// Protocol version understood by a journal writer. Version 4 makes immutable
/// full-snapshot branch events authoritative before updating the canonical
/// Markdown/sidecar projection.
public enum JournalWriterProtocolVersion: Int, Codable, Comparable, Sendable {
    /// Legacy schema-v2 pair writer. It may register its presence, but can
    /// never satisfy activation of the revisioned writer.
    case legacyPairV2 = 2
    case revisionedPairV3 = 3
    case branchSnapshotV4 = 4

    public static func < (
        lhs: JournalWriterProtocolVersion,
        rhs: JournalWriterProtocolVersion
    ) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A privacy-safe acknowledgement from one known writer installation. Device
/// identity is a caller-provided SHA-256 digest; raw device names and paths are
/// never persisted in the activation manifest.
public struct JournalWriterDeviceAcknowledgement: Codable, Equatable, Sendable {
    public var deviceIdentityDigest: String
    public var appBuild: Int
    public var protocolVersion: JournalWriterProtocolVersion

    public init(
        deviceIdentityDigest: String,
        appBuild: Int,
        protocolVersion: JournalWriterProtocolVersion
    ) {
        self.deviceIdentityDigest = deviceIdentityDigest.lowercased()
        self.appBuild = appBuild
        self.protocolVersion = protocolVersion
    }
}

/// Immutable shared capability-lineage identity bound into an activated
/// repository. Production registry resolutions always provide this value. A
/// nil value is retained only for isolated compatibility tests that construct
/// synthetic activations without touching a shared registry.
public struct JournalWriterCapabilityLineage: Codable, Equatable, Sendable {
    public var lineageID: String
    public var headEventHash: String
    public var generation: UInt64

    public init(lineageID: String, headEventHash: String, generation: UInt64) {
        self.lineageID = lineageID.lowercased()
        self.headEventHash = headEventHash.lowercased()
        self.generation = generation
    }
}

/// Local, validated activation projection consumed by one repository writer.
///
/// This value is constructed from the coordinated shared capability registry
/// and rebound to the caller's descriptor root identity. It is not decoded
/// directly from shared bytes and is not itself the shared on-disk manifest.
/// Shipping a reader that understands v3 does not activate v3 writes. Every
/// known writer must first acknowledge the minimum compatible build.
public struct JournalVersionedWriterActivation: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var rootIdentityDigest: String
    public var minimumCompatibleBuild: Int
    public var requiredDeviceIdentityDigests: [String]
    public var acknowledgements: [JournalWriterDeviceAcknowledgement]
    public var explicitApprovalID: UUID
    public var approvedAt: Date
    public var capabilityLineage: JournalWriterCapabilityLineage?

    public init(
        rootIdentityDigest: String,
        minimumCompatibleBuild: Int,
        requiredDeviceIdentityDigests: [String],
        acknowledgements: [JournalWriterDeviceAcknowledgement],
        explicitApprovalID: UUID,
        approvedAt: Date,
        capabilityLineage: JournalWriterCapabilityLineage? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.rootIdentityDigest = rootIdentityDigest.lowercased()
        self.minimumCompatibleBuild = minimumCompatibleBuild
        self.requiredDeviceIdentityDigests = requiredDeviceIdentityDigests.map {
            $0.lowercased()
        }
        self.acknowledgements = acknowledgements
        self.explicitApprovalID = explicitApprovalID
        self.approvedAt = approvedAt
        self.capabilityLineage = capabilityLineage
    }
}

public enum JournalVersionedWriterBlockReason: String, Codable, Sendable {
    case disabledByDefault
    case malformedActivation
    case rootIdentityMismatch
    case currentBuildTooOld
    case currentDeviceNotAcknowledged
    case missingDeviceAcknowledgement
    case incompatibleDeviceAcknowledgement
}

public enum JournalVersionedWriterDecision: Equatable, Sendable {
    case blocked(JournalVersionedWriterBlockReason)
    case enabled
}

enum JournalRepositoryWriterPolicy: Equatable, Sendable {
    /// Safe default for the first rollout: read legacy/v3, but expose no v3
    /// mutation path and never upgrade files as a read side effect.
    case readOnlyCompatibility

    /// Compatibility/testing escape hatch only. This mode cannot guarantee
    /// cross-device atomicity: Markdown and schema-v2 sidecars have no shared
    /// revision token, while durable operation receipts and recovery live only
    /// on the writing installation. A different installation can therefore
    /// accept a crash-partial legacy pair as a new digest. Production must stay
    /// read-only until the revisioned v3 writer is explicitly activated.
    case legacyCompatibleWrites

    case activated(JournalVersionedWriterActivation)

    public func decision(
        expectedRootIdentityDigest: String,
        currentDeviceIdentityDigest: String,
        currentBuild: Int
    ) -> JournalVersionedWriterDecision {
        guard case let .activated(activation) = self else {
            return .blocked(.disabledByDefault)
        }
        return Self.evaluate(
            activation,
            expectedRootIdentityDigest: expectedRootIdentityDigest,
            currentDeviceIdentityDigest: currentDeviceIdentityDigest,
            currentBuild: currentBuild
        )
    }

    private static func evaluate(
        _ activation: JournalVersionedWriterActivation,
        expectedRootIdentityDigest: String,
        currentDeviceIdentityDigest: String,
        currentBuild: Int
    ) -> JournalVersionedWriterDecision {
        let rootDigest = activation.rootIdentityDigest.lowercased()
        let expectedRootDigest = expectedRootIdentityDigest.lowercased()
        let currentDeviceDigest = currentDeviceIdentityDigest.lowercased()
        let required = activation.requiredDeviceIdentityDigests.map { $0.lowercased() }
        let acknowledgementIDs = activation.acknowledgements.map {
            $0.deviceIdentityDigest.lowercased()
        }

        guard activation.schemaVersion == JournalVersionedWriterActivation.currentSchemaVersion,
              activation.minimumCompatibleBuild > 0,
              !required.isEmpty,
              Set(required).count == required.count,
              Set(acknowledgementIDs).count == acknowledgementIDs.count,
              Self.isSHA256(rootDigest),
              Self.isSHA256(expectedRootDigest),
              Self.isSHA256(currentDeviceDigest),
              required.allSatisfy(Self.isSHA256),
              acknowledgementIDs.allSatisfy(Self.isSHA256),
              activation.capabilityLineage.map({ lineage in
                  Self.isSHA256(lineage.lineageID)
                      && Self.isSHA256(lineage.headEventHash)
                      && lineage.generation > 0
              }) ?? true
        else {
            return .blocked(.malformedActivation)
        }
        guard rootDigest == expectedRootDigest else {
            return .blocked(.rootIdentityMismatch)
        }
        guard currentBuild >= activation.minimumCompatibleBuild else {
            return .blocked(.currentBuildTooOld)
        }
        guard required.contains(currentDeviceDigest) else {
            return .blocked(.currentDeviceNotAcknowledged)
        }

        let acknowledgements = Dictionary(
            uniqueKeysWithValues: activation.acknowledgements.map {
                ($0.deviceIdentityDigest.lowercased(), $0)
            }
        )
        guard required.allSatisfy({ acknowledgements[$0] != nil }) else {
            return .blocked(.missingDeviceAcknowledgement)
        }
        guard required.allSatisfy({ deviceID in
            guard let acknowledgement = acknowledgements[deviceID] else { return false }
            return acknowledgement.appBuild >= activation.minimumCompatibleBuild
                && acknowledgement.protocolVersion >= .revisionedPairV3
        }) else {
            return .blocked(.incompatibleDeviceAcknowledgement)
        }
        return .enabled
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64
            && value.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
    }
}
