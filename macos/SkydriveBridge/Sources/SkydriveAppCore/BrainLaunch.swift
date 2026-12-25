import Foundation
import SkydriveBrainClient

/// Starts or adopts the brain. `BrainSupervisor` is the real implementation; tests may substitute a fake.
public protocol BrainLauncher: AnyObject, Sendable {
    func ensureRunning(secret: String) throws -> BrainSupervisor.Running
    func stop()
    var onCrash: (@Sendable (Int32) -> Void)? { get set }
}

extension BrainSupervisor: BrainLauncher {}

public enum PlannerMode: String, CaseIterable, Sendable, Identifiable {
    /// No AI provider is connected yet. Instructions fail with planner_not_configured.
    case none
    /// Simple commands on this Mac (fixed grammar + Accessibility labels). NOT AI; no key, nothing leaves the Mac. Default.
    case local
    /// Scripted test planner. NOT AI. Lets the user try the full flow without a provider.
    case scripted
    /// Real AI through the provider chosen in Settings › AI (Gemini, Claude, OpenAI, ...). Sends instructions and
    /// screenshots to that provider only. Stored as "ai"; the Stage 5 value "gemini" is migrated by Prefs.
    case ai
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .none: "None (no AI provider connected)"
        case .local: "Simple commands on this Mac (no AI, no key)"
        case .scripted: "Scripted test planner (not AI)"
        case .ai: "AI provider (real AI, sends screenshots to the provider you choose)"
        }
    }
}

public enum LaunchConfigError: Error, CustomStringConvertible {
    case nodeNotFound, repoNotFound(String), missingAPIKey(String), providerNotConfigured(String)
    public var description: String {
        switch self {
        case .nodeNotFound: "Node.js was not found. Install Node 24 or set SKYDRIVE_NODE_PATH."
        case .repoNotFound(let p): "Brain code not found at \(p). Rebuild the app with scripts/build-app.sh."
        case .missingAPIKey(let p): "No \(p) API key. Add one in Settings › AI, or choose another planner."
        case .providerNotConfigured(let why): why
        }
    }
}

/// Where the brain code and node live. Development builds bake both paths into Info.plist
/// (`SkydriveRepoRoot`, `SkydriveNodePath`, written by scripts/build-app.sh). Environment variables override.
public struct BrainLaunchSettings: Sendable {
    public var repoRoot: URL
    public var node: URL
    public var port: Int = 8765
    public var lockFile: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ZeusSkydrive/brain.lock")

    public init(repoRoot: URL, node: URL) { self.repoRoot = repoRoot; self.node = node }

    public static func resolve(bundle: Bundle = .main, env: [String: String] = ProcessInfo.processInfo.environment) throws -> BrainLaunchSettings {
        let fm = FileManager.default
        guard let root = env["SKYDRIVE_REPO_ROOT"] ?? bundle.object(forInfoDictionaryKey: "SkydriveRepoRoot") as? String else {
            throw LaunchConfigError.repoNotFound("(not configured)")
        }
        let rootURL = URL(fileURLWithPath: root)
        guard fm.fileExists(atPath: rootURL.appendingPathComponent("src/brain/main.js").path) else { throw LaunchConfigError.repoNotFound(root) }
        let candidates = [env["SKYDRIVE_NODE_PATH"], bundle.object(forInfoDictionaryKey: "SkydriveNodePath") as? String,
                          "/opt/homebrew/bin/node", "/usr/local/bin/node"].compactMap { $0 }
        guard let node = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else { throw LaunchConfigError.nodeNotFound }
        return BrainLaunchSettings(repoRoot: rootURL, node: URL(fileURLWithPath: node))
    }

    /// `provider`: which AI provider the "ai" planner uses (default: the one chosen in Settings).
    /// `apiKey`: key lookup by provider id (default: that provider's Keychain item).
    public func supervisor(planner: PlannerMode, provider: AIProviderSettings = .current(),
                           apiKey: (String) -> String? = { ProviderKeyStore(provider: $0).load() }) throws -> BrainSupervisor {
        var c = BrainSupervisor.Config(nodeExecutable: node, script: repoRoot.appendingPathComponent("src/brain/main.js"),
                                       allowedRoot: repoRoot, lockFile: lockFile, port: port)
        switch planner {
        case .none: break
        case .local: c.extraEnvironment["SKYDRIVE_BRAIN_PLANNER"] = "local"
        case .scripted: c.extraEnvironment["SKYDRIVE_BRAIN_PLANNER"] = "scripted"
        case .ai:
            guard let info = provider.info else { throw LaunchConfigError.providerNotConfigured("Choose an AI provider in Settings › AI.") }
            let key = info.needsKey ? apiKey(provider.id) : nil
            if info.needsKey, key?.isEmpty ?? true { throw LaunchConfigError.missingAPIKey(info.label) }
            if provider.model.isEmpty { throw LaunchConfigError.providerNotConfigured("Choose a model for \(info.label) in Settings › AI.") }
            if info.customEndpoint, provider.baseURL.isEmpty { throw LaunchConfigError.providerNotConfigured("Enter the endpoint URL for \(info.label) in Settings › AI.") }
            c.extraEnvironment["SKYDRIVE_BRAIN_PLANNER"] = "vision"
            c.providerLine = try provider.configLine(apiKey: key) // stdin only: never argv, env or logs
        }
        return BrainSupervisor(config: c)
    }
}
