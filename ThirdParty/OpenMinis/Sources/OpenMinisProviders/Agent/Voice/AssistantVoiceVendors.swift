// Written for Daypost, after OpenMinis's VoiceProviderTemplate and
// VoiceProviderFactory (https://github.com/OpenMinis/OpenMinis, GPL-3.0): the
// voice services the Assistant can read replies with. Upstream's vendor list,
// base URLs, voices and routing, unchanged; every one signs in with an API key
// the user pastes (no vendor sign-ins). Daypost keeps the choice on its own
// (upstream rides on the chat provider list), and the key in the Keychain,
// synced through iCloud Keychain like the MCP secrets.
import Foundation
import Security

public struct AssistantVoiceVendor: Identifiable, Equatable, Sendable {
    public struct Voice: Identifiable, Equatable, Sendable {
        public let id: String
        public let name: String
    }

    /// Which request field a listed voice goes in (upstream's mock models are
    /// the voice for ElevenLabs and Deepgram, a voice name for Azure).
    public enum VoiceField: Sendable { case model, voice }

    public let id: String
    public let name: String
    public let baseURL: String
    public let voices: [Voice]
    public let voiceField: VoiceField
    /// Upstream's note under the key field.
    public let note: String?
}

public enum AssistantVoiceVendors {
    /// Upstream's TTS vendors (Groq only transcribes, so it is not here). The
    /// OpenAI voice list is Daypost's; the others are upstream's.
    public static let all: [AssistantVoiceVendor] = [
        vendor("openai", "OpenAI", "https://api.openai.com",
               voices: ["alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer", "verse"].map { .init(id: $0, name: $0.capitalized) },
               field: .voice),
        vendor("elevenlabs", "ElevenLabs", "https://api.elevenlabs.io", voices: [
            .init(id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel (EN, F)"), .init(id: "pNInz6obpgDQGcFmaJgB", name: "Adam (EN, M)"),
            .init(id: "EXAVITQu4vr4xnSDxMaL", name: "Bella (EN, F)"), .init(id: "ErXwobaYiN019PkySvjV", name: "Antoni (EN, M)"),
        ], field: .model),
        vendor("deepgram", "Deepgram", "https://api.deepgram.com", voices: [
            .init(id: "aura-asteria-en", name: "Aura Asteria (EN, F)"), .init(id: "aura-luna-en", name: "Aura Luna (EN, F)"),
            .init(id: "aura-orion-en", name: "Aura Orion (EN, M)"),
        ], field: .model),
        vendor("azure-tts", "Azure Speech", "https://eastasia.tts.speech.microsoft.com", voices: [
            .init(id: "zh-CN-XiaoxiaoNeural", name: "Xiaoxiao (ZH, F)"), .init(id: "zh-CN-YunxiNeural", name: "Yunxi (ZH, M)"),
            .init(id: "zh-CN-YunyangNeural", name: "Yunyang (ZH, M)"), .init(id: "zh-TW-HsiaoChenNeural", name: "HsiaoChen (TW, F)"),
            .init(id: "en-US-JennyNeural", name: "Jenny (EN, F)"), .init(id: "en-US-GuyNeural", name: "Guy (EN, M)"),
            .init(id: "en-US-AriaNeural", name: "Aria (EN, F)"), .init(id: "en-US-DavisNeural", name: "Davis (EN, M)"),
        ], field: .voice,
               note: "Enter the Azure Speech Services subscription key. Set the base URL to your region, e.g. https://eastasia.tts.speech.microsoft.com"),
        vendor("gemini", "Google Gemini", "https://generativelanguage.googleapis.com/v1beta",
               voices: ["Kore", "Puck", "Charon", "Fenrir", "Aoede", "Leda", "Orus", "Zephyr"].map { .init(id: $0, name: $0) }, field: .voice),
        vendor("minimax", "MiniMax", "https://api.minimax.io"),
        vendor("alibaba", "Alibaba Cloud (DashScope)", "https://dashscope.aliyuncs.com/compatible-mode"),
        vendor("xai", "xAI", "https://api.x.ai"),
        vendor("openrouter", "OpenRouter", "https://openrouter.ai/api"),
        vendor("mimo", "Xiaomi MiMo", "https://api.xiaomimimo.com"),
        vendor("doubao", "Doubao (Volcano Engine)", "https://openspeech.bytedance.com",
               note: "Enter the API Key from the Volcano Engine new console."),
        vendor("xunfei", "iFlytek", "https://iat-api.xfyun.cn",
               note: "iFlytek needs App ID and API Secret — enter them as \"appId;apiKey;apiSecret\"."),
    ]

    private static func vendor(
        _ id: String, _ name: String, _ baseURL: String,
        voices: [AssistantVoiceVendor.Voice] = [], field: AssistantVoiceVendor.VoiceField = .voice, note: String? = nil
    ) -> AssistantVoiceVendor {
        AssistantVoiceVendor(id: id, name: name, baseURL: baseURL, voices: voices, voiceField: field, note: note)
    }

    public static func vendor(_ id: String) -> AssistantVoiceVendor? { all.first { $0.id == id } }

    /// Upstream's VoiceProviderFactory.make, by vendor instead of base URL.
    static func provider(vendor: String, baseURL: String?, apiKey: String?) -> VoiceProvider? {
        let base = baseURL.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        let id = "daypost-voice-\(vendor)"
        switch vendor {
        case "openai": return VoiceProvider(providerId: id, baseURL: base ?? "https://api.openai.com", apiKey: apiKey)
        case "elevenlabs": return ElevenLabsVoiceProvider(providerId: id, baseURL: base ?? "https://api.elevenlabs.io", apiKey: apiKey)
        case "deepgram": return DeepgramVoiceProvider(providerId: id, baseURL: base ?? "https://api.deepgram.com", apiKey: apiKey)
        case "azure-tts":
            var azure = base ?? "https://eastasia.tts.speech.microsoft.com"
            if azure.hasSuffix("/cognitiveservices") { azure = String(azure.dropLast("/cognitiveservices".count)) }
            return AzureTTSVoiceProvider(providerId: id, baseURL: azure, apiKey: apiKey)
        case "gemini": return GeminiVoiceProvider(providerId: id, baseURL: base ?? "https://generativelanguage.googleapis.com/v1beta", apiKey: apiKey)
        case "minimax": return MiniMaxVoiceProvider(providerId: id, baseURL: base ?? "https://api.minimax.io", apiKey: apiKey)
        case "alibaba": return AlibabaVoiceProvider(providerId: id, baseURL: base ?? "https://dashscope.aliyuncs.com/compatible-mode", apiKey: apiKey)
        case "xai": return XAIVoiceProvider(providerId: id, baseURL: base ?? "https://api.x.ai", apiKey: apiKey)
        case "openrouter": return OpenRouterVoiceProvider(providerId: id, baseURL: base ?? "https://openrouter.ai/api", apiKey: apiKey)
        case "mimo": return MimoVoiceProvider(providerId: id, baseURL: base ?? "https://api.xiaomimimo.com", apiKey: apiKey)
        case "doubao": return DoubaoVoiceProvider(providerId: id, apiKey: apiKey)
        case "xunfei":
            let parts = (apiKey ?? "").split(separator: ";", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard parts.count >= 3 else { return nil }
            return XunfeiVoiceProvider(providerId: id, appId: parts[0], apiKey: parts[1], apiSecret: parts[2])
        default: return nil
        }
    }

    /// The model and voice the vendor uses when the user picked none.
    public static func defaults(_ vendor: String) -> (model: String, voice: String)? {
        provider(vendor: vendor, baseURL: nil, apiKey: vendor == "xunfei" ? "a;b;c" : nil)
            .map { ($0.defaultVoiceOutputModel(), $0.defaultVoiceOutputVoice()) }
    }
}

/// The voice service the Assistant reads with; nil vendor is the system voice.
public struct AssistantVoiceOutputConfig: Codable, Equatable, Sendable {
    public var vendor: String?
    public var baseURL: String?
    public var model: String?
    public var voice: String?

    public init(vendor: String? = nil, baseURL: String? = nil, model: String? = nil, voice: String? = nil) {
        self.vendor = vendor
        self.baseURL = baseURL
        self.model = model
        self.voice = voice
    }

    public var usesSystemVoice: Bool { vendor == nil }
}

/// Vendor API keys, one per vendor, synced through iCloud Keychain. Another
/// device without the key reads with the system voice and says why.
public final class AssistantVoiceKeys: @unchecked Sendable {
    private let service = "daypost.assistant.voice"
    private let memory: NSMutableDictionary?
    private let lock = NSLock()

    /// `inMemory` for tests.
    public init(inMemory: Bool = false) {
        memory = inMemory ? NSMutableDictionary() : nil
    }

    public func key(_ vendor: String) -> String? {
        if let memory { return lock.withLock { memory[vendor] as? String } }
        var query = base(vendor)
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public func setKey(_ key: String?, _ vendor: String) {
        let key = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let memory {
            return lock.withLock { if let key, !key.isEmpty { memory[vendor] = key } else { memory.removeObject(forKey: vendor) } }
        }
        var query = base(vendor)
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        SecItemDelete(query as CFDictionary)
        guard let key, !key.isEmpty else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(base(vendor).merging(attributes) { _, new in new } as CFDictionary, nil)
    }

    private func base(_ vendor: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: vendor,
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}

/// Turns reply text into audio with the chosen vendor.
public struct AssistantVoiceService: Sendable {
    public enum Failure: Error, Equatable {
        case systemVoice
        case needsKey(String)
        case unsupported(String)
    }

    public let config: AssistantVoiceOutputConfig
    public let keys: AssistantVoiceKeys

    public init(config: AssistantVoiceOutputConfig, keys: AssistantVoiceKeys) {
        self.config = config
        self.keys = keys
    }

    /// Upstream's VoiceOutputRequest for this config: a listed voice goes in
    /// the field its vendor reads.
    public func request(_ text: String, speed: Float) -> VoiceOutputRequestValues {
        let vendor = config.vendor.flatMap(AssistantVoiceVendors.vendor)
        var model = config.model?.nilIfBlank
        var voice = config.voice?.nilIfBlank
        if vendor?.voiceField == .model, let picked = voice, vendor?.voices.contains(where: { $0.id == picked }) == true {
            model = picked
            voice = nil
        }
        return VoiceOutputRequestValues(input: text, model: model, voice: voice, speed: speed == 1 ? nil : speed)
    }

    /// The vendor's provider with its key; why not, when it can't be built.
    func provider() throws -> VoiceProvider {
        guard let vendor = config.vendor else { throw Failure.systemVoice }
        let key = keys.key(vendor)
        guard let key, !key.isEmpty else { throw Failure.needsKey(vendor) }
        guard let provider = AssistantVoiceVendors.provider(vendor: vendor, baseURL: config.baseURL, apiKey: key),
              provider.supportsVoiceOutput else { throw Failure.unsupported(vendor) }
        return provider
    }

    public func synthesize(_ text: String, speed: Float) async throws -> Data {
        let values = request(text, speed: speed)
        return try await provider().synthesize(VoiceOutputRequest(
            input: values.input, model: values.model, voice: values.voice, speed: values.speed
        ))
    }

    /// The URL request upstream would send, for checking without a network.
    func urlRequest(_ text: String, speed: Float) throws -> URLRequest {
        let values = request(text, speed: speed)
        return try provider().buildVoiceOutputRequest(VoiceOutputRequest(
            input: values.input, model: values.model, voice: values.voice, speed: values.speed
        ))
    }
}

public struct VoiceOutputRequestValues: Equatable, Sendable {
    public let input: String
    public let model: String?
    public let voice: String?
    public let speed: Float?
}

private extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespaces).isEmpty ? nil : self }
}
