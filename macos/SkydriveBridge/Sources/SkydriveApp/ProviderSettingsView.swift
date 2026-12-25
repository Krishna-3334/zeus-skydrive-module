import SwiftUI
import SkydriveAppCore
import SkydriveBrainClient

/// Settings › AI › AI providers. Paste a key, click Save: it goes into the Keychain (one item per provider), is checked
/// against the provider at once, and is handed to the brain over its private pipe the next time the brain starts.
/// No files, environment variables or terminal involved. Nothing here sends a screenshot.
struct ProvidersSection: View {
    let model: AppModel
    @AppStorage(AIProviderSettings.defaultProviderKey) private var defaultProvider = "gemini"
    @AppStorage(Prefs.planner) private var planner = PlannerMode.local.rawValue
    @State private var editing = UserDefaults.standard.string(forKey: AIProviderSettings.defaultProviderKey) ?? "gemini"
    @State private var refresh = 0

    var body: some View {
        if model.brainConfigStale {
            Section {
                HStack(alignment: .top) {
                    Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Restart the brain to use your new AI settings").font(.headline)
                        Text("The brain receives the provider, model and key when it starts. Restarting takes a few seconds"
                             + (model.restartInterruptsSession ? " and ends your current session." : "."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    RestartBrainButton(model: model)
                }
            }
        }
        Section("AI providers") {
            ForEach(AIProviderInfo.all) { info in
                let s = AIProviderSettings(id: info.id)
                let selected = info.id == defaultProvider && planner == PlannerMode.ai.rawValue
                HStack {
                    Button {
                        editing = info.id
                        guard !selected, s.isConfigured, s.lastTest?.ok == true else { return }
                        defaultProvider = info.id
                        planner = PlannerMode.ai.rawValue
                        model.aiSettingsChanged()
                    } label: {
                        HStack {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(info.label).foregroundStyle(.primary)
                                Text(info.statusLabel).font(.caption2).foregroundStyle(info.implemented ? Color.secondary : Color.orange)
                            }
                            Spacer()
                            StatusPill(text: s.connectionStatus)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button { editing = info.id } label: {
                        Image(systemName: "chevron.right").font(.caption)
                            .foregroundStyle(editing == info.id ? Color.accentColor : .secondary)
                            .frame(width: 24, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Edit provider settings without switching")
                }
                .id("\(info.id)-\(refresh)")
            }
            Text("Click a connected provider to select it, then restart the brain to apply. Use the arrow to edit settings without switching.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let info = AIProviderInfo.info(editing) {
            ProviderEditor(info: info, isDefault: info.id == defaultProvider && planner == PlannerMode.ai.rawValue,
                           makeDefault: {
                               defaultProvider = info.id
                               planner = PlannerMode.ai.rawValue
                               model.aiSettingsChanged()
                           },
                           changed: { affectsBrain in refresh += 1; if affectsBrain { model.aiSettingsChanged() } })
                .id(info.id)
        }
    }
}

/// Restarting the brain never happens on its own. If a session is open, the user is asked first, because a restart ends it.
struct RestartBrainButton: View {
    let model: AppModel
    @State private var confirm = false
    var body: some View {
        Button("Restart Brain") { if model.restartInterruptsSession { confirm = true } else { model.startBrain() } }
            .confirmationDialog("Restart the brain now?", isPresented: $confirm) {
                Button("End Session and Restart", role: .destructive) { model.stop(); model.startBrain() }
                Button("Not Now", role: .cancel) {}
            } message: { Text("Your current session will end. Anything Skydrive was doing stops.") }
    }
}

private struct StatusPill: View {
    let text: String
    var color: Color {
        switch text { case "Connected": .green; case "Test failed": .red; case "Not connected": .secondary; default: .orange }
    }
    var body: some View {
        Text(text).font(.caption.weight(.medium)).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}

private struct ProviderEditor: View {
    let info: AIProviderInfo
    let isDefault: Bool
    let makeDefault: () -> Void
    let changed: (_ affectsBrain: Bool) -> Void

    @AppStorage("claudeCodexFallback") private var fallback = false
    @State private var keyDraft = ""
    @State private var showKey = false
    @State private var model = ""
    @State private var baseURL = ""
    @State private var assumeVision = false
    @State private var hasKey = false
    @State private var hint: String?
    @State private var message: String?
    @State private var check: ProviderCheck?
    @State private var models: [String] = []
    @State private var busy = false
    @State private var confirmRemove = false
    @FocusState private var keyFocused: Bool

    private var settings: AIProviderSettings { AIProviderSettings(id: info.id) }

    var body: some View {
        Section(info.label) {
            if !info.implemented {
                Text("Uses Zeus's OpenAI-compatible connection with \(info.label)'s address. Zeus hasn't verified this provider, so run Test Connection before relying on it.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if info.id == "anthropic" {
                Toggle("Retry Claude outages and rate limits with ChatGPT via Codex", isOn: $fallback)
                    .onChange(of: fallback) { _, _ in changed(isDefault) }
                Text("When enabled, failed steps can send your screenshot, task and step history to OpenAI and use your ChatGPT allowance.").font(.caption)
            }
            if info.id == "codex" {
                Text("Uses the ChatGPT account signed into the Codex CLI. Each AI step sends a screenshot and task to OpenAI. Plan limits apply.").font(.caption)
                Button("Sign in with ChatGPT") { Task { await run(action: "login") } }.disabled(busy)
                Text("Use auto for the Codex default or enter a vision model ID. Test Connection checks local sign-in only.").font(.caption)
            } else if info.needsKey { keyRows } else {
                LabeledContent("API key") { Text(info.local ? "Not needed: runs on this Mac" : "Optional (not sent)").foregroundStyle(.secondary) }
            }
            if info.local || info.customEndpoint || !baseURL.isEmpty {
                TextField(info.customEndpoint ? "Endpoint URL (https://…/v1)" : "Endpoint URL", text: $baseURL)
                    .onSubmit { settings.baseURL = baseURL; changed(isDefault) }
                if info.customEndpoint || info.local {
                    Text("Use https://. Plain http:// works only for this Mac (localhost).").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                TextField("Model", text: $model).onSubmit { settings.model = model; changed(isDefault) }
                if !models.isEmpty {
                    Menu("Choose") { ForEach(models.prefix(200), id: \.self) { m in Button(m) { model = m; settings.model = m; changed(isDefault) } } }
                        .fixedSize()
                }
                if info.id != "codex" { Button("Refresh Models") { Task { await run(action: "models") } }.disabled(busy || (info.needsKey && !hasKey)) }
            }
            Toggle("This model accepts images (only for models Zeus doesn't know)", isOn: $assumeVision)
                .onChange(of: assumeVision) { _, v in settings.assumeVision = v; changed(isDefault) }
            HStack {
                Button("Test Connection") { Task { await run(action: "test") } }.disabled(busy || (info.needsKey && !hasKey))
                if busy { ProgressView().controlSize(.small); Text("Checking…").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button(isDefault ? "In Use" : "Use \(info.label)") { save(); makeDefault() }
                    .disabled(isDefault || (info.needsKey && !hasKey))
                    .help(isDefault ? "Zeus uses this provider" : "Send screenshots and instructions to \(info.label) from now on (after Restart Brain)")
            }
            if let check { CheckResult(check: check, model: model, provider: info.label) }
            else if let last = settings.lastTest {
                Text("Last test \(last.at.formatted(date: .abbreviated, time: .shortened)): \(last.summary)")
                    .font(.caption).foregroundStyle(last.ok ? .green : .red)
            }
            if let message { Text(message).font(.caption).foregroundStyle(.red) }
        }
        .onAppear(perform: reload)
        .onDisappear(perform: save)
    }

    @ViewBuilder private var keyRows: some View {
        LabeledContent("API key") {
            if hasKey { Text("Saved in your Keychain\(hint.map { " · \($0)" } ?? "")").foregroundStyle(.green) }
            else { Text("Not set").foregroundStyle(.orange) }
        }
        HStack {
            Group {
                if showKey { TextField(placeholder, text: $keyDraft) } else { SecureField(placeholder, text: $keyDraft) }
            }
            .focused($keyFocused)
            .onSubmit { Task { await saveKey() } }
            Button { showKey.toggle() } label: { Image(systemName: showKey ? "eye.slash" : "eye") }
                .buttonStyle(.borderless).help(showKey ? "Hide the key" : "Show the key while you paste")
            Button(hasKey ? "Update" : "Save") { Task { await saveKey() } }
                .keyboardShortcut(.defaultAction)
                .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty || busy)
            Button("Remove", role: .destructive) { confirmRemove = true }.disabled(!hasKey || busy)
        }
        .confirmationDialog("Remove the \(info.label) key?", isPresented: $confirmRemove) {
            Button("Remove Key", role: .destructive) {
                if !settings.removeKey() { message = "Couldn't remove the key from your Keychain." }
                check = nil; reload(); changed(isDefault)
            }
        } message: { Text("It's deleted from your Keychain. Zeus can't use \(info.label) until you add a key again.") }
    }

    private var placeholder: String { hasKey ? "Paste a new key to replace the saved one" : "Paste your \(info.label) API key" }

    private func reload() {
        let s = settings
        hasKey = s.hasKey; hint = s.keyStore.maskedHint; model = s.model; baseURL = s.baseURL; assumeVision = s.assumeVision
    }
    private func save() { settings.model = model; settings.baseURL = baseURL; settings.assumeVision = assumeVision }

    /// Save = store in the Keychain, then test it right away so the status says whether it works.
    @MainActor private func saveKey() async {
        message = nil
        do { try settings.saveKey(keyDraft) }
        catch let e as ProviderKeyError { message = e.message; return }
        catch { message = "Couldn't save the key in your Keychain."; return }
        keyDraft = ""; showKey = false; check = nil
        reload(); changed(isDefault)
        await run(action: "test")
    }

    @MainActor private func run(action: String) async {
        save()
        guard let launch = try? BrainLaunchSettings.resolve() else { message = "Can't find the brain code or Node.js to run the check."; return }
        busy = true; message = nil
        defer { busy = false }
        let line: String
        do { line = try settings.configLine(action: action, apiKey: info.needsKey ? settings.keyStore.load() : nil) }
        catch { message = "Couldn't prepare the request."; return }
        let r = await ProviderTool.run(settings: launch, requestLine: line, timeout: action == "login" ? 120 : 40)
        if action == "models" {
            if r.ok { models = r.models; if r.models.isEmpty { message = "\(info.label) returned no models." } } else { message = r.error }
            return
        }
        check = r
        if info.id == "codex" {
            settings.lastTest = ProviderTestRecord(ok: r.ok, at: Date(), summary: r.ok ? "ChatGPT signed in locally" : "Check Codex login")
            changed(false)
            return
        }
        if r.ok { models = r.models }
        let usable = r.ok && r.usableReason == nil && r.vision == "true"
        let summary = !r.ok ? (r.error ?? "failed") : usable ? "key works; \(model) reads images" : (r.usableReason ?? "key works; \(model) not confirmed for screenshots")
        settings.lastTest = ProviderTestRecord(ok: r.ok, at: Date(), summary: summary)
        changed(false)
    }
}

private struct CheckResult: View {
    let check: ProviderCheck
    let model: String
    let provider: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if check.ok && provider == "ChatGPT via Codex" {
                Label("Signed in to ChatGPT. Model access is checked on first use.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if check.ok {
                Label("Connected: \(provider) accepted the key (\(check.models.count) models available).", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if check.modelListed == false { Label("\"\(model)\" isn't in \(provider)'s model list. Check the name or use Choose.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                switch check.vision {
                case "true"?: Text("\(model) reads images, which Zeus needs. Computer use with this model hasn't been tried yet: start with a simple task.").foregroundStyle(.secondary)
                case "false"?: Label("\(model) can't read images, so it can't see your screen. Choose a vision model.", systemImage: "eye.slash").foregroundStyle(.orange)
                default: Text("Zeus doesn't know whether \(model) reads images. If it does, turn on \"This model accepts images\".").foregroundStyle(.orange)
                }
                if check.nativeComputerUse == true {
                    Text("\(provider) also offers its own computer-use mode for this model; Zeus uses its screenshot mode for now.").foregroundStyle(.secondary)
                }
                if let why = check.usableReason { Text(why).foregroundStyle(.orange) }
            } else {
                Label(check.error ?? "The test failed.", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
        }
        .font(.caption)
    }
}
