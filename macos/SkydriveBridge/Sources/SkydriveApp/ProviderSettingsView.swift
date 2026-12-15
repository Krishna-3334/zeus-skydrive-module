import SwiftUI
import SkydriveAppCore
import SkydriveBrainClient

/// Settings › AI › AI providers: keys (Keychain, one per provider), endpoint, model (with discovery), connection test,
/// default provider. Nothing here sends a screenshot: "Test connection" only lists the provider's models.
struct ProvidersSection: View {
    let onChange: () -> Void
    @AppStorage(AIProviderSettings.defaultProviderKey) private var defaultProvider = "gemini"
    @State private var editing = UserDefaults.standard.string(forKey: AIProviderSettings.defaultProviderKey) ?? "gemini"
    @State private var tested: [String: Bool] = [:] // this run only
    @State private var refresh = 0 // re-read Keychain/UserDefaults after changes

    var body: some View {
        Section("AI providers") {
            ForEach(AIProviderInfo.all) { info in
                let s = AIProviderSettings(id: info.id)
                HStack {
                    Image(systemName: info.id == defaultProvider ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(info.id == defaultProvider ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(info.label)
                        Text(info.statusLabel).font(.caption2).foregroundStyle(info.implemented ? Color.secondary : Color.orange)
                    }
                    Spacer()
                    Text(status(info, s)).font(.caption).foregroundStyle(statusColor(info, s))
                    Button(editing == info.id ? "Editing" : "Edit") { editing = info.id }.disabled(editing == info.id)
                }
                .id("\(info.id)-\(refresh)")
            }
            Text("The selected circle is the provider Zeus uses. Every provider gets the same screenshots and the same safety checks; nothing is sent to a provider you haven't selected.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let info = AIProviderInfo.info(editing) {
            ProviderEditor(info: info, isDefault: info.id == defaultProvider,
                           makeDefault: { defaultProvider = info.id; onChange() },
                           changed: { refresh += 1 }, tested: { tested[info.id] = $0; refresh += 1 })
                .id(info.id)
        }
    }

    private func status(_ info: AIProviderInfo, _ s: AIProviderSettings) -> String {
        if info.needsKey && !s.hasKey { return "Not connected" }
        switch tested[info.id] {
        case true?: return "Connected"
        case false?: return "Test failed"
        case nil: return info.needsKey ? "Key saved, not tested" : "Not tested"
        }
    }
    private func statusColor(_ info: AIProviderInfo, _ s: AIProviderSettings) -> Color {
        if info.needsKey && !s.hasKey { return .secondary }
        return tested[info.id] == true ? .green : tested[info.id] == false ? .red : .orange
    }
}

private struct ProviderEditor: View {
    let info: AIProviderInfo
    let isDefault: Bool
    let makeDefault: () -> Void
    let changed: () -> Void
    let tested: (Bool) -> Void

    @State private var keyDraft = ""
    @State private var model = ""
    @State private var baseURL = ""
    @State private var assumeVision = false
    @State private var hasKey = false
    @State private var message: String?
    @State private var check: ProviderCheck?
    @State private var models: [String] = []
    @State private var busy = false

    private var settings: AIProviderSettings { AIProviderSettings(id: info.id) }

    var body: some View {
        Section(info.label) {
            if !info.implemented {
                Text("Uses Zeus's OpenAI-compatible adapter with \(info.label)'s endpoint. Zeus hasn't verified this provider's API, so test it before relying on it.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if info.needsKey {
                LabeledContent("API key") { Text(hasKey ? "Saved in your Keychain" : "Not set").foregroundStyle(hasKey ? .green : .orange) }
                HStack {
                    SecureField(hasKey ? "Paste a new key to replace it" : "Paste your \(info.label) API key", text: $keyDraft)
                    Button(hasKey ? "Update" : "Save") {
                        do { try settings.keyStore.save(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)); keyDraft = ""; message = nil }
                        catch { message = "Couldn't save the key in your Keychain." }
                        reload(); changed()
                    }.disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Remove", role: .destructive) { settings.keyStore.delete(); check = nil; reload(); changed() }.disabled(!hasKey)
                }
            } else {
                LabeledContent("API key") { Text(info.local ? "Not needed (runs on this Mac)" : "Optional: none sent").foregroundStyle(.secondary) }
            }
            TextField(info.customEndpoint ? "Endpoint URL (https://…/v1)" : "Endpoint URL", text: $baseURL)
                .onSubmit { settings.baseURL = baseURL; changed() }
            HStack {
                TextField("Model", text: $model).onSubmit { settings.model = model; changed() }
                if !models.isEmpty {
                    Menu("Choose") { ForEach(models.prefix(200), id: \.self) { m in Button(m) { model = m; settings.model = m } } }
                        .fixedSize()
                }
                Button("Refresh models") { Task { await run(action: "models") } }.disabled(busy || (info.needsKey && !hasKey))
            }
            Toggle("This model accepts images (for models Zeus doesn't know)", isOn: $assumeVision)
                .onChange(of: assumeVision) { _, v in settings.assumeVision = v }
            HStack {
                Button("Test connection") { Task { await run(action: "test") } }.disabled(busy || (info.needsKey && !hasKey))
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(isDefault ? "Default provider" : "Make Default") { save(); makeDefault() }.disabled(isDefault)
            }
            if let check { CheckResult(check: check, model: model) }
            if let message { Text(message).font(.caption).foregroundStyle(.red) }
            Text("Test connection asks \(info.label) for its model list: it proves the key works and spends no tokens. Screenshots go to \(info.label) only while it is the default provider and a session is running.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear(perform: reload)
        .onDisappear(perform: save)
    }

    private func reload() {
        let s = settings
        hasKey = s.hasKey; model = s.model; baseURL = s.baseURL; assumeVision = s.assumeVision
    }
    private func save() { settings.model = model; settings.baseURL = baseURL; settings.assumeVision = assumeVision }

    @MainActor private func run(action: String) async {
        save()
        guard let launch = try? BrainLaunchSettings.resolve() else { message = "Can't find the brain code or Node.js to run the check."; return }
        busy = true; message = nil
        defer { busy = false }
        let line: String
        do { line = try settings.configLine(action: action, apiKey: info.needsKey ? settings.keyStore.load() : nil) }
        catch { message = "Couldn't prepare the request."; return }
        let r = await ProviderTool.run(settings: launch, requestLine: line)
        if action == "models" {
            if r.ok { models = r.models; message = r.models.isEmpty ? "\(info.label) returned no models." : nil } else { message = r.error }
        } else {
            check = r; if r.ok { models = r.models }
            tested(r.ok && r.usableReason == nil)
        }
    }
}

private struct CheckResult: View {
    let check: ProviderCheck
    let model: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if check.ok {
                Label("Connected: \(check.models.count) model(s) available to this key", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if check.modelListed == false { Text("\"\(model)\" isn't in this provider's model list. Check the name.").foregroundStyle(.orange) }
                if let v = check.vision {
                    Text(v == "true" ? "\(model) reads images: usable for computer use" : v == "false" ? "\(model) can't read images: not usable for computer use" : "Zeus doesn't know whether \(model) reads images")
                        .foregroundStyle(v == "true" ? Color.secondary : Color.orange)
                }
                if check.nativeComputerUse == true {
                    Text("The provider offers native computer use for this model; Zeus uses its own screenshot mode for now.").foregroundStyle(.secondary)
                }
                if let why = check.usableReason { Text(why).foregroundStyle(.orange) }
            } else {
                Label(check.error ?? "The test failed.", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
        }
        .font(.caption)
    }
}
