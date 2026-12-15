import Foundation
import SkydriveBrainClient

/// The AI providers Zeus can use. Mirrors src/brain/providers/index.js (a test checks they agree).
/// `implemented`: own adapter, checked against the vendor's docs. `compatible`: shared OpenAI-compatible adapter with
/// a preset endpoint, not separately verified against that vendor.
public struct AIProviderInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let implemented: Bool
    public let needsKey: Bool
    public let defaultBaseURL: String
    public let defaultModel: String
    public let local: Bool
    public let customEndpoint: Bool

    public static let all: [AIProviderInfo] = [
        .init(id: "gemini", label: "Google Gemini", implemented: true, needsKey: true, defaultBaseURL: "https://generativelanguage.googleapis.com/v1beta", defaultModel: "gemini-3.8-flash", local: false, customEndpoint: false),
        .init(id: "anthropic", label: "Anthropic Claude", implemented: true, needsKey: true, defaultBaseURL: "https://api.anthropic.com/v1", defaultModel: "claude-sonnet-5-5", local: false, customEndpoint: false),
        .init(id: "openai", label: "OpenAI", implemented: true, needsKey: true, defaultBaseURL: "https://api.openai.com/v1", defaultModel: "gpt-6.2-astra", local: false, customEndpoint: false),
        .init(id: "openrouter", label: "OpenRouter", implemented: false, needsKey: true, defaultBaseURL: "https://openrouter.ai/api/v1", defaultModel: "", local: false, customEndpoint: false),
        .init(id: "groq", label: "Groq", implemented: false, needsKey: true, defaultBaseURL: "https://api.groq.com/openai/v1", defaultModel: "", local: false, customEndpoint: false),
        .init(id: "xai", label: "xAI Grok", implemented: false, needsKey: true, defaultBaseURL: "https://api.x.ai/v1", defaultModel: "", local: false, customEndpoint: false),
        .init(id: "deepseek", label: "DeepSeek", implemented: false, needsKey: true, defaultBaseURL: "https://api.deepseek.com/v1", defaultModel: "", local: false, customEndpoint: false),
        .init(id: "mistral", label: "Mistral", implemented: false, needsKey: true, defaultBaseURL: "https://api.mistral.ai/v1", defaultModel: "", local: false, customEndpoint: false),
        .init(id: "ollama", label: "Ollama (this Mac)", implemented: false, needsKey: false, defaultBaseURL: "http://localhost:11434/v1", defaultModel: "", local: true, customEndpoint: false),
        .init(id: "custom", label: "Custom OpenAI-compatible", implemented: false, needsKey: false, defaultBaseURL: "", defaultModel: "", local: false, customEndpoint: true),
    ]
    public static func info(_ id: String) -> AIProviderInfo? { all.first { $0.id == id } }

    public var statusLabel: String { implemented ? "Supported" : "OpenAI-compatible (unverified)" }
}

/// Per-provider settings (UserDefaults; never the key) + the key (Keychain, one item per provider).
public struct AIProviderSettings: @unchecked Sendable { // UserDefaults is thread-safe
    public static let defaultProviderKey = "aiProvider"
    public let id: String
    let defaults: UserDefaults
    let keys: @Sendable (String) -> ProviderKeyStore

    public init(id: String, defaults: UserDefaults = .standard, keys: @escaping @Sendable (String) -> ProviderKeyStore = { ProviderKeyStore(provider: $0) }) {
        self.id = id; self.defaults = defaults; self.keys = keys
    }
    public static func current(_ d: UserDefaults = .standard) -> AIProviderSettings {
        AIProviderSettings(id: d.string(forKey: defaultProviderKey) ?? "gemini", defaults: d)
    }

    public var info: AIProviderInfo? { AIProviderInfo.info(id) }
    public var model: String {
        get { defaults.string(forKey: "aiModel.\(id)").flatMap { $0.isEmpty ? nil : $0 } ?? info?.defaultModel ?? "" }
        nonmutating set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "aiModel.\(id)") }
    }
    public var baseURL: String {
        get { defaults.string(forKey: "aiBaseURL.\(id)").flatMap { $0.isEmpty ? nil : $0 } ?? info?.defaultBaseURL ?? "" }
        nonmutating set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "aiBaseURL.\(id)") }
    }
    /// The user's explicit statement that a model Zeus doesn't know accepts images.
    public var assumeVision: Bool {
        get { defaults.bool(forKey: "aiAssumeVision.\(id)") }
        nonmutating set { defaults.set(newValue, forKey: "aiAssumeVision.\(id)") }
    }
    public var keyStore: ProviderKeyStore { keys(id) }
    public var hasKey: Bool { keyStore.exists }
    /// Ready to try: key present when needed and a model chosen (the brain still validates the rest).
    public var isConfigured: Bool { (info?.needsKey == false || hasKey) && !model.isEmpty && (!(info?.customEndpoint ?? false) || !baseURL.isEmpty) }

    /// The JSON line given to the brain or provider tool over stdin. Holds the key: never log it.
    public func configLine(action: String? = nil, apiKey: String?) throws -> String {
        var cfg: [String: Any] = ["provider": id, "model": model]
        if let action { cfg["action"] = action }
        if let k = apiKey, !k.isEmpty { cfg["api_key"] = k }
        if !baseURL.isEmpty { cfg["base_url"] = baseURL }
        if assumeVision { cfg["assume_vision"] = true }
        return String(data: try JSONSerialization.data(withJSONObject: cfg, options: [.sortedKeys]), encoding: .utf8) ?? "{}"
    }
}

/// Result of Settings' "Test connection" / "Refresh models" (from src/brain/provider-tool.js).
public struct ProviderCheck: Sendable, Equatable {
    public var ok: Bool
    public var error: String?
    public var kind: String?
    public var models: [String]
    public var modelListed: Bool?
    public var vision: String?          // "true" / "false" / "unknown"
    public var nativeComputerUse: Bool?
    public var usableReason: String?    // why the chosen model can't be used, if so

    public static func parse(_ data: Data) -> ProviderCheck {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ProviderCheck(ok: false, error: "The provider check returned nothing readable.", kind: "tool", models: [])
        }
        let caps = o["capabilities"] as? [String: Any]
        let usable = o["usable"] as? [String: Any]
        return ProviderCheck(ok: o["ok"] as? Bool ?? false, error: o["error"] as? String, kind: o["kind"] as? String,
                             models: o["models"] as? [String] ?? [], modelListed: o["model_listed"] as? Bool,
                             vision: caps.map { "\($0["vision"] ?? "unknown")" }, nativeComputerUse: caps?["nativeComputerUse"] as? Bool,
                             usableReason: (usable?["ok"] as? Bool) == false ? usable?["reason"] as? String : nil)
    }
}

/// Runs `node src/brain/provider-tool.js` with one JSON request on stdin (the key never goes in argv or env).
public enum ProviderTool {
    public static func run(settings: BrainLaunchSettings, requestLine: String, timeout: TimeInterval = 40) async -> ProviderCheck {
        await withCheckedContinuation { (cont: CheckedContinuation<ProviderCheck, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: runSync(settings: settings, requestLine: requestLine, timeout: timeout))
            }
        }
    }

    static func runSync(settings: BrainLaunchSettings, requestLine: String, timeout: TimeInterval) -> ProviderCheck {
        let p = Process()
        p.executableURL = settings.node
        p.arguments = [settings.repoRoot.appendingPathComponent("src/brain/provider-tool.js").path]
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()] // nothing inherited: no keys in env
        let input = Pipe(), output = Pipe()
        p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return ProviderCheck(ok: false, error: "Couldn't run the provider check: \(error.localizedDescription)", kind: "tool", models: []) }
        input.fileHandleForWriting.write(Data((requestLine + "\n").utf8))
        try? input.fileHandleForWriting.close()
        let done = DispatchSemaphore(value: 0)
        var data = Data()
        DispatchQueue.global().async { data = output.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            return ProviderCheck(ok: false, error: "The provider didn't answer in \(Int(timeout)) s.", kind: "timeout", models: [])
        }
        p.waitUntilExit()
        return ProviderCheck.parse(data)
    }
}
