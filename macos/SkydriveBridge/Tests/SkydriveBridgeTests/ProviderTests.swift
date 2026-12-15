// Stage 7: provider-independent AI. No real API keys and no network to any vendor: keys are fake, the Keychain is
// not touched (ProviderKeyStore is only read through injected closures), and the one network test targets a closed
// port on this Mac.
import Testing
import Foundation
@testable import SkydriveBrainClient
@testable import SkydriveAppCore

private func suite() -> UserDefaults {
    let name = "skydrive-test-\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!; d.removePersistentDomain(forName: name); return d
}

private func launchSettings() throws -> BrainLaunchSettings {
    guard let node = findNode() else { throw LaunchConfigError.nodeNotFound }
    return BrainLaunchSettings(repoRoot: repoRoot, node: node)
}

private func providerLine(_ s: BrainSupervisor) throws -> [String: Any] {
    let line = try #require(s.config.providerLine)
    return try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
}

@Suite struct ProviderConfig {
    @Test func swiftAndNodeAgreeOnTheProviderList() async throws {
        let s = try launchSettings()
        let p = Process()
        p.executableURL = s.node
        p.arguments = [s.repoRoot.appendingPathComponent("src/brain/provider-tool.js").path]
        let inp = Pipe(), out = Pipe()
        p.standardInput = inp; p.standardOutput = out
        try p.run()
        inp.fileHandleForWriting.write(Data("{\"action\":\"catalog\"}\n".utf8)); try inp.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        let o = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let node = try #require(o["providers"] as? [[String: Any]])
        #expect(node.map { $0["id"] as? String } == AIProviderInfo.all.map(\.id))
        for (n, sw) in zip(node, AIProviderInfo.all) {
            #expect((n["status"] as? String == "implemented") == sw.implemented, "\(sw.id) status")
            #expect(n["needs_key"] as? Bool == sw.needsKey, "\(sw.id) needs_key")
            #expect(n["base_url"] as? String == sw.defaultBaseURL, "\(sw.id) base_url")
            #expect(n["default_model"] as? String == sw.defaultModel, "\(sw.id) default_model")
        }
        #expect(AIProviderInfo.all.filter(\.implemented).map(\.id) == ["gemini", "anthropic", "openai"])
    }

    @Test func aiPlannerPassesTheChosenProviderOnStdinOnly() throws {
        let d = suite()
        var s = try launchSettings(); s.port = 1
        let claude = AIProviderSettings(id: "anthropic", defaults: d)
        claude.model = "claude-opus-5-5"
        let sup = try s.supervisor(planner: .ai, provider: claude, apiKey: { $0 == "anthropic" ? "sk-ant-FAKE-0123456789" : nil })
        let cfg = try providerLine(sup)
        #expect(cfg["provider"] as? String == "anthropic")
        #expect(cfg["model"] as? String == "claude-opus-5-5")
        #expect(cfg["api_key"] as? String == "sk-ant-FAKE-0123456789")
        #expect(sup.config.extraEnvironment["SKYDRIVE_BRAIN_PLANNER"] == "vision")
        #expect(!sup.config.extraEnvironment.values.contains { $0.contains("sk-ant") }, "key never in the environment")
    }

    @Test func switchingProviderChangesOnlyTheProviderLine() throws {
        let d = suite()
        let s = try launchSettings()
        let keys: (String) -> String? = { "key-for-\($0)-0123456789" }
        let a = try providerLine(s.supervisor(planner: .ai, provider: AIProviderSettings(id: "gemini", defaults: d), apiKey: keys))
        let b = try providerLine(s.supervisor(planner: .ai, provider: AIProviderSettings(id: "openai", defaults: d), apiKey: keys))
        #expect(a["provider"] as? String == "gemini" && a["model"] as? String == "gemini-3.8-flash")
        #expect(b["provider"] as? String == "openai" && b["model"] as? String == "gpt-6.2-astra")
        #expect(b["api_key"] as? String == "key-for-openai-0123456789", "each provider uses its own key")
    }

    @Test func missingKeyModelOrEndpointIsExplainedBeforeLaunch() throws {
        let d = suite()
        let s = try launchSettings()
        #expect(throws: LaunchConfigError.self) { try s.supervisor(planner: .ai, provider: AIProviderSettings(id: "openai", defaults: d), apiKey: { _ in nil }) }
        #expect(throws: LaunchConfigError.self) { try s.supervisor(planner: .ai, provider: AIProviderSettings(id: "groq", defaults: d), apiKey: { _ in "k-0123456789" }) }
        #expect(throws: LaunchConfigError.self) {
            let c = AIProviderSettings(id: "custom", defaults: d); c.model = "my-vl"
            return try s.supervisor(planner: .ai, provider: c, apiKey: { _ in nil })
        }
        let ollama = AIProviderSettings(id: "ollama", defaults: d); ollama.model = "llava"
        let cfg = try providerLine(s.supervisor(planner: .ai, provider: ollama, apiKey: { _ in nil }))
        #expect(cfg["api_key"] == nil, "Ollama runs without a key")
        #expect(cfg["base_url"] as? String == "http://localhost:11434/v1")
    }

    @Test func perProviderSettingsAreSeparate() {
        let d = suite()
        let a = AIProviderSettings(id: "openai", defaults: d), b = AIProviderSettings(id: "groq", defaults: d)
        a.model = "gpt-6.2-astra"; b.model = "llama-4-scout"; b.assumeVision = true; a.baseURL = "https://proxy.example.com/v1"
        #expect(a.model == "gpt-6.2-astra" && b.model == "llama-4-scout")
        #expect(!a.assumeVision && b.assumeVision)
        #expect(b.baseURL == "https://api.groq.com/openai/v1", "unset endpoint falls back to the preset")
        #expect(d.dictionaryRepresentation().values.allSatisfy { !"\($0)".contains("0123456789") }, "keys never go to UserDefaults")
    }

    @Test func stage5GeminiSettingsAreMigrated() {
        let d = suite()
        d.set("gemini", forKey: Prefs.planner); d.set("gemini-3.8-pro", forKey: Prefs.geminiModel)
        Prefs.migrate(d)
        #expect(d.string(forKey: Prefs.planner) == "ai")
        #expect(d.string(forKey: AIProviderSettings.defaultProviderKey) == "gemini")
        #expect(AIProviderSettings(id: "gemini", defaults: d).model == "gemini-3.8-pro")
    }

    @Test func connectionTestFailuresAreReportedWithoutTheKey() async throws {
        let d = suite()
        let s = try launchSettings()
        let c = AIProviderSettings(id: "custom", defaults: d)
        c.baseURL = "http://127.0.0.1:9/v1" // closed port on this Mac
        c.model = "x"
        let key = "sk-SECRET-should-not-leak-42"
        let r = await ProviderTool.run(settings: s, requestLine: try c.configLine(action: "test", apiKey: key), timeout: 20)
        #expect(!r.ok); #expect(r.kind == "network")
        #expect(!(r.error ?? "").contains("sk-SECRET"))
        let bad = await ProviderTool.run(settings: s, requestLine: "not json", timeout: 10)
        #expect(!bad.ok && bad.kind == "config")
    }

    @Test func checkResultParsing() {
        let r = ProviderCheck.parse(Data(#"{"ok":true,"models":["a","b"],"model_listed":false,"capabilities":{"vision":"unknown","nativeComputerUse":true},"usable":{"ok":false,"reason":"Zeus can't confirm"}}"#.utf8))
        #expect(r.ok && r.models == ["a", "b"] && r.modelListed == false && r.vision == "unknown" && r.nativeComputerUse == true)
        #expect(r.usableReason == "Zeus can't confirm")
        #expect(!ProviderCheck.parse(Data("garbage".utf8)).ok)
    }
}

@Suite(.serialized) @MainActor struct ProviderBrainIntegration {
    /// A provider setup the brain can't use (text-only model) must not crash it: the brain starts and the first
    /// instruction fails with the explanation. Nothing is sent anywhere (validation happens before any request).
    @Test func unusableProviderExplainsInsteadOfCrashing() async throws {
        let d = suite()
        guard let node = findNode() else { throw LaunchConfigError.nodeNotFound }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-prov-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var s = BrainLaunchSettings(repoRoot: repoRoot, node: node)
        s.port = freePort(); s.lockFile = dir.appendingPathComponent("brain.lock")
        let ds = AIProviderSettings(id: "deepseek", defaults: d); ds.model = "deepseek-chat"
        let model = AppModel(secretStore: InMemorySecretStore(), makeLauncher: { [s] in try s.supervisor(planner: .ai, provider: ds, apiKey: { _ in "sk-FAKE-0123456789" }) })
        defer { model.shutdown() }
        model.startBrain()
        let end = Date().addingTimeInterval(10)
        while model.phase != .ready && Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(model.phase == .ready)
        #expect(model.brainInfo?.planner == "unconfigured")
        #expect(!model.isRealAI)
        #expect(model.send("open notes"))
        let end2 = Date().addingTimeInterval(8)
        while !model.transcript.contains(where: { $0.kind == .error }) && Date() < end2 { try await Task.sleep(nanoseconds: 20_000_000) }
        let err = model.transcript.first { $0.kind == .error }?.text ?? ""
        #expect(err.contains("can't read images"), "got: \(err)")
        #expect(!err.contains("sk-FAKE"))
    }
}
