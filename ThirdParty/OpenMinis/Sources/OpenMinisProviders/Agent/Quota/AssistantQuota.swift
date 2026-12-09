// Written for Daypost, after OpenMinis's provider quota
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0, `QuotaStore`,
// `ProviderQuotaSection`, `QuotaDetailSheet`): what the model service itself
// reports about the account behind the Assistant's connection — a prepaid
// balance, credits, usage windows. Vendor detection, the adapters, merging,
// status, refresh gates and formatting are upstream's, unchanged
// (`Upstream/Providers/Quota`). Daypost has one connection at a time and no
// subscription sign-ins, so this keeps the pools of that one account, in
// memory, and asks again at most every 10 minutes (upstream's gate) while the
// Assistant is on screen.
import Foundation
import Observation

public struct AssistantQuotaLine: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var value: String
    public var detail: String?
    /// Upstream's `QuotaTone` raw value: normal, healthy, caution, critical, muted.
    public var tone: String
}

public enum AssistantQuotaState: Equatable, Sendable {
    /// No Assistant connection yet.
    case noConnection
    /// The provider has nothing Daypost can ask; the reason in words.
    case unsupported(String)
    case loading
    case shown(headline: String?, tone: String, lines: [AssistantQuotaLine], updated: Date, source: String)
    case failed(String)
}

@MainActor
@Observable
public final class AssistantQuota {
    public private(set) var state: AssistantQuotaState = .noConnection
    public private(set) var isRefreshing = false
    /// The provider's own usage or billing page, when upstream knows it.
    public private(set) var consoleURL: URL?

    @ObservationIgnored private let transport: any QuotaHTTPTransport
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var subject: QuotaSubjectID?
    @ObservationIgnored private var pools: [QuotaPoolKey: QuotaPool] = [:]
    @ObservationIgnored private var bindings: [QuotaPoolBinding] = []
    @ObservationIgnored private var record: QuotaRefreshRecord?
    @ObservationIgnored private var relayKind: RelayKind?

    public convenience init() {
        self.init(transport: QuotaURLSessionTransport.shared, now: Date.init)
    }

    init(transport: any QuotaHTTPTransport, now: @escaping () -> Date) {
        self.transport = transport
        self.now = now
    }

    /// The short line for compact places ("Balance ¥12.30"), nil without data.
    public var headline: String? {
        if case .shown(let headline, _, _, _, _) = state { return headline }
        return nil
    }

    public var headlineTone: String? {
        if case .shown(_, let tone, _, _, _) = state { return tone }
        return nil
    }

    static func descriptor(_ connection: OpenMinisConnection) -> QuotaInstanceDescriptor {
        let kind: QuotaInstanceDescriptor.ProviderKind = switch connection.api {
        case .anthropic: .anthropic
        case .openAIChat: .openAI
        case .openAIResponses: .openAIResponses
        case .gemini: .gemini
        }
        // Never OAuth: Daypost signs in to no vendor subscription.
        return QuotaInstanceDescriptor(
            instanceId: "daypost", label: connection.model, providerKind: kind, isOAuth: false,
            isEnabled: true, customBaseURL: connection.baseURL
        )
    }

    /// Asks the provider when upstream's gate allows: `forced` is the user's
    /// Refresh (30 s debounce); otherwise at most every 10 minutes, with
    /// backoff after failures and none after the key was refused.
    public func refresh(for connection: OpenMinisConnection?, forced: Bool) async {
        guard let connection, !connection.apiKey.isEmpty else {
            reset(to: .noConnection)
            consoleURL = nil
            return
        }
        let descriptor = Self.descriptor(connection)
        let vendor = QuotaVendorDetector.vendor(for: descriptor)
        let adapter = QuotaAdapterRegistry.adapter(for: vendor)
        consoleURL = QuotaConsoleLink.url(for: descriptor)
        let capability = adapter.capability(for: descriptor)
        guard capability.active else {
            reset(to: .unsupported(Self.reason(capability.unsupportedReason)))
            return
        }
        let subject = QuotaSubjectID(vendor: vendor, accountKey: QuotaAccountKey.derive(from: connection.apiKey))
        if subject != self.subject {
            reset(to: .loading)
            self.subject = subject
        }
        guard !isRefreshing, QuotaRefreshGate.decide(record, now: now(), forced: forced).isAllowed else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let started = now()
        do {
            let outcome = try await adapter.fetch(QuotaFetchContext(
                descriptor: descriptor, subjectId: subject, credential: connection.apiKey,
                transport: transport, now: started, relayKindHint: relayKind
            ))
            guard self.subject == subject else { return }
            QuotaMerge.ingest(outcome.snapshot, authoritative: outcome.isComplete, pools: &pools, bindings: &bindings)
            relayKind = outcome.relayKind ?? relayKind
            record = QuotaRefreshGate.recordSuccess(record, now: started, forced: forced)
            render()
        } catch {
            guard self.subject == subject else { return }
            let failure = error as? QuotaFetchError ?? QuotaFetchError(kind: .network, detail: "network")
            record = QuotaRefreshGate.recordFailure(record, error: failure.persisted(at: started), now: started, forced: forced)
            if pools.isEmpty { state = .failed(Self.reason(failure.kind)) } else { render() }
        }
    }

    private func reset(to state: AssistantQuotaState) {
        subject = nil
        pools = [:]
        bindings = []
        record = nil
        relayKind = nil
        self.state = state
    }

    private func render() {
        let at = now()
        let shown = pools.values.filter { $0.kind != .rateLimit }.sorted { $0.id.rawValue < $1.id.rawValue }
        guard !shown.isEmpty else {
            state = .unsupported("The provider answered, but reported no balance or quota for this key.")
            return
        }
        let head = QuotaHeadline.pick(Array(pools.values), now: at)
        var lines: [AssistantQuotaLine] = []
        for pool in shown {
            let status = QuotaStatusRules.poolStatus(pool, now: at)
            let value = pool.amounts?.remaining.map { QuotaFormat.amount($0, unit: pool.unit) }
                ?? QuotaFormat.shortText(pool: pool, status: status)
                ?? "—"
            let breakdown = pool.amounts.flatMap { QuotaFormat.breakdown($0, unit: pool.unit) }
            lines.append(AssistantQuotaLine(
                id: pool.id.rawValue, title: pool.vendorLabel ?? Self.kindName(pool.kind), value: value,
                detail: breakdown, tone: QuotaToneRules.tone(status).rawValue
            ))
            for window in pool.windows {
                let fraction = QuotaBarRules.windowFraction(window, in: pool)
                var detail: String?
                if let resets = window.resetsAt {
                    detail = "Resets " + resets.formatted(date: .abbreviated, time: .shortened)
                }
                lines.append(AssistantQuotaLine(
                    id: pool.id.rawValue + "#" + window.id,
                    title: (pool.vendorLabel ?? Self.kindName(pool.kind)) + " · " + QuotaFormat.windowLabel(window),
                    value: fraction.map { "\(Int(($0 * 100).rounded()))% used" } ?? "—",
                    detail: detail, tone: QuotaToneRules.tone(status).rawValue
                ))
            }
        }
        let source = shown.first.map { QuotaFormat.source($0.provenance.source) } ?? ""
        state = .shown(
            headline: head.flatMap { QuotaFormat.shortText(pool: $0.pool, status: $0.status) },
            tone: head.map { QuotaToneRules.pillTone($0.status).rawValue } ?? QuotaTone.muted.rawValue,
            lines: lines, updated: record?.succeededAt ?? at, source: source
        )
    }

    static func kindName(_ kind: QuotaPool.Kind) -> String {
        switch kind {
        case .prepaidBalance: "Balance"
        case .spendCap: "Spending limit"
        case .allowance: "Allowance"
        case .usageWindow: "Usage"
        case .rateLimit: "Rate limit"
        }
    }

    static func reason(_ reason: QuotaSubject.UnsupportedReason?) -> String {
        switch reason {
        case .vendorHasNoQuotaAPI: "This provider offers no balance or quota API. Its own console shows your usage."
        case .passiveNotImplemented: "This provider reports usage only in its console."
        case .capabilityProbeFailed: "This server did not answer a balance or quota request."
        case .providerTypeUnsupported, .unknownVendor, nil: "Daypost can't read a balance or quota from this provider."
        }
    }

    static func reason(_ kind: QuotaError.Kind) -> String {
        switch kind {
        case .unauthorized, .forbidden: "The provider refused the key for its balance request."
        case .rateLimited: "The provider asked to wait before asking again."
        case .network: "Couldn't reach the provider."
        case .notFound, .unsupportedResponse, .badResponse: "This server did not answer a balance or quota request."
        case .server: "The provider had a problem answering."
        case .missingCredential: "No API key."
        }
    }
}
