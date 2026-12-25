import Foundation
import Testing
@testable import SkydriveAppCore
import SkydriveBrainClient
import SkydriveCapture
import SkydriveProtocol

// The app's side of live perception. Synthetic frames only; the AI brain below is started but never given a request,
// so it opens no connection to a provider.

@Suite struct ChangedAreaReporting {
    private func header(_ rect: [Int]?) throws -> [String: Any] {
        let d = try BinaryFrame.encode(session: "s1234567", frameID: "f1234567", seq: 1, capturedAt: 1, width: 100, height: 100,
                                       changedRect: rect, image: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        let n = d.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        let o = try JSONSerialization.jsonObject(with: d.subdata(in: 4..<(4 + n))) as? [String: Any]
        return o?["data"] as? [String: Any] ?? [:]
    }

    @Test func frameHeaderSaysWhatChanged() throws {
        #expect(try header([1, 2, 3, 4])["changed_rect"] as? [String: Int] == ["x": 1, "y": 2, "w": 3, "h": 4])
        #expect(try header([])["changed_rect"] as? [String: Int] == ["x": 0, "y": 0, "w": 0, "h": 0], "unchanged")
        #expect(try header(nil)["changed_rect"] == nil, "unknown is left out, which the brain treats as changed")
    }

    @Test func changesInFramesThatWereHeldBackAreNotLost() {
        var a = ChangedArea()
        a.add([10, 10, 5, 5]); a.add(nil); a.add([100, 40, 10, 10])
        #expect(a.take() == [10, 10, 100, 40])
        #expect(a.rect == nil); #expect(a.take() == [])
    }
}

@Suite(.serialized) @MainActor struct LiveStreamSafety {
    @Test func withdrawnActionTakesItsCardAwayAndCannotBeAllowed() async throws {
        let h = try ComputerHarness(); defer { h.cleanup() }
        h.model.executionEnabled = true
        await h.active()
        #expect(h.model.send("[propose][withdraw] click send"))
        await h.until("card") { h.model.pendingConfirmation != nil }
        await h.until("card gone") { h.model.pendingConfirmation == nil }
        h.model.confirmPending() // a click on Allow that comes too late
        await h.until("done") { h.summary != nil }
        #expect(h.summary == "fixture withdrew the action")
        #expect(h.poster.events.isEmpty)
        #expect(h.model.transcript.contains { $0.footnote == "Not done: no longer needed" })
    }

    @Test func aLiveModelIsDisclosedAsAStream() async throws {
        guard let node = findNode() else { throw LaunchConfigError.nodeNotFound }
        let name = "skydrive-live-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!; defer { d.removePersistentDomain(forName: name) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (modelName, streams) in [("gemini-3.8-live", true), ("gemini-3.8-flash", false)] {
            var s = BrainLaunchSettings(repoRoot: repoRoot, node: node)
            s.port = freePort(); s.lockFile = dir.appendingPathComponent("\(modelName).lock")
            let g = AIProviderSettings(id: "gemini", defaults: d); g.model = modelName
            let model = AppModel(secretStore: InMemorySecretStore(), makeLauncher: { [s] in try s.supervisor(planner: .ai, provider: g, apiKey: { _ in "FAKE-key-0123456789" }) })
            defer { model.shutdown() }
            #expect(!model.streamsScreen)
            model.startBrain()
            let end = Date().addingTimeInterval(8)
            while model.phase != .ready && Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
            #expect(model.isRealAI); #expect(model.streamsScreen == streams, "\(model.brainInfo?.planner ?? "-")")
        }
    }
}
