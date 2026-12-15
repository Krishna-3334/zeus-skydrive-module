// Protocol smoke client: connect, authenticate, create and start a session, send one instruction,
// print the stream, then pause and emergency-stop. It NEVER executes actions: every proposal is
// validated by ActionGate and reported back as "skipped" (execution is not implemented in this build).
//
// Usage: skydrive-bridge [ws-url] "instruction text"
// Env:   SKYDRIVE_BRAIN_SECRET_FILE (default ~/Library/Application Support/ZeusSkydrive/brain.secret)
import Foundation
import SkydriveProtocol
import SkydriveSafety
import SkydriveBrainClient

let args = Array(CommandLine.arguments.dropFirst())
let url = args.first.flatMap { $0.hasPrefix("ws://") ? URL(string: $0) : nil } ?? BrainProtocol.defaultURL
let instruction = args.last(where: { !$0.hasPrefix("ws://") }) ?? "Say hello"
let secretPath = ProcessInfo.processInfo.environment["SKYDRIVE_BRAIN_SECRET_FILE"].map { URL(fileURLWithPath: $0) } ?? BrainSecret.defaultPath

let secret: String
do { secret = try BrainSecret.load(from: secretPath) } catch { FileHandle.standardError.write(Data("error: \(error)\n".utf8)); exit(2) }

let client = BrainClient(url: url, secret: secret, clientName: "skydrive-bridge-cli")
func out(_ s: String) { print(s); fflush(stdout) }

Task {
    for await ev in client.events {
        switch ev {
        case .connected(let v, let hb): out("connected v\(v) heartbeat=\(hb)ms"); client.createSession()
        case .message(let e):
            switch e.type {
            case "session.created": out("session.created"); client.startSession()
            case "session.state":
                let st = e.data["state"]?.string ?? "?"; out("session.state \(st)")
                if st == "active", client.safety.state == .active, !started { started = true; _ = client.sendInstruction(instruction) }
            case "ai.text.delta": out("ai.text.delta \(e.data["delta"]?.string ?? "")")
            case "instruction.completed", "instruction.failed", "instruction.cancelled":
                out("\(e.type) \(e.data["code"]?.string ?? "") \(e.data["summary"]?.string ?? e.data["message"]?.string ?? "")")
                client.pause(); client.emergencyStop(reason: "smoke test complete")
                out("local safety state: \(client.safety.state.rawValue)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { client.shutdown(); exit(0) }
            default: out(e.type)
            }
        case .proposal(let p, let decision):
            out("action.propose \(p.type) gate=\(decision)")
            if case .needsConfirmation = decision { client.reportConfirmation(actionID: p.actionID, decision: "required") }
            client.reportResult(actionID: p.actionID, status: "skipped", detail: "execution not implemented in this build")
        case .brainError(let code, let msg): out("error \(code): \(msg)")
        case .disconnected(let reason): out("disconnected: \(reason)")
        case .reconnecting(let n, let d): out("reconnecting attempt \(n) in \(String(format: "%.2f", d))s")
        case .reattached(let st): out("reattached (brain state \(st)); local state \(client.safety.state.rawValue), waiting for explicit resume")
        case .sessionLost(let why): out("session lost: \(why)"); exit(1)
        case .permanentlyUnavailable(let why): out("brain unavailable: \(why)"); exit(1)
        }
    }
}
nonisolated(unsafe) var started = false
client.connect()
DispatchQueue.main.asyncAfter(deadline: .now() + 10) { out("timeout"); exit(3) }
RunLoop.main.run()
