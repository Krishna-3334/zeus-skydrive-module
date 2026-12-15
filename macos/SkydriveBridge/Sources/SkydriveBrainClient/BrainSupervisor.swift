import Foundation

/// Starts, adopts, watches and stops the local Node brain.
///
/// Rules (see docs/brain_lifecycle.md):
/// - Only a validated node binary and a script inside an allowed root are ever started. No shell, no PATH lookup
///   at spawn time.
/// - The secret goes over the child's stdin pipe. Never argv, never the environment.
/// - The child's environment is rebuilt from an allowlist; the parent's environment is not inherited.
/// - If a live brain already holds the instance lock, it is adopted instead of starting a second one.
/// - stdin stays open for the child's lifetime: if this process dies, the child sees EOF and shuts down.
public final class BrainSupervisor: @unchecked Sendable {
    public struct Config: Sendable {
        public var nodeExecutable: URL
        public var script: URL
        /// The script must resolve inside this directory.
        public var allowedRoot: URL
        public var lockFile: URL
        /// 0 = let the brain pick a free port (reported in its ready line).
        public var port: Int = 8765
        /// Extra tuning variables. Only keys starting with SKYDRIVE_BRAIN_ are passed; SECRET keys are refused.
        public var extraEnvironment: [String: String] = [:]
        public var readyTimeout: Double = 10
        public var stopGrace: Double = 3
        /// Optional second stdin line (JSON provider config incl. API key). Never argv, never the environment.
        public var providerLine: String?
        public init(nodeExecutable: URL, script: URL, allowedRoot: URL, lockFile: URL, port: Int = 8765) {
            self.nodeExecutable = nodeExecutable; self.script = script; self.allowedRoot = allowedRoot; self.lockFile = lockFile; self.port = port
        }
    }

    public enum Origin: Equatable, Sendable { case spawned, adopted }
    public struct Running: Equatable, Sendable {
        public let pid: Int32; public let port: Int; public let origin: Origin
        /// "none", "scripted", or nil when unknown. Reported by the brain itself (ready line / lock file).
        public let planner: String?
        public init(pid: Int32, port: Int, origin: Origin, planner: String? = nil) { self.pid = pid; self.port = port; self.origin = origin; self.planner = planner }
    }

    public enum SupervisorError: Error, Equatable, CustomStringConvertible {
        case untrustedExecutable(String), untrustedScript(String), readyTimeout, exitedEarly(Int32), badEnvironment(String)
        public var description: String {
            switch self {
            case .untrustedExecutable(let s): "refusing node executable: \(s)"
            case .untrustedScript(let s): "refusing brain script: \(s)"
            case .readyTimeout: "brain did not report ready in time"
            case .exitedEarly(let c): "brain exited before ready (status \(c))"
            case .badEnvironment(let s): "refusing environment variable \(s)"
            }
        }
    }

    public let config: Config
    /// Called on an unexpected exit of a brain this supervisor spawned. Not called after `stop()`.
    public var onCrash: (@Sendable (Int32) -> Void)?

    private let lock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stopping = false
    private var current: Running?

    public init(config: Config) { self.config = config }

    public var running: Running? { lock.withLock { current } }

    // MARK: - Validation

    /// Absolute, symlinks resolved, regular file, executable, not writable by group/others, owned by root or us.
    public static func validateExecutable(_ url: URL) throws -> URL {
        guard url.path.hasPrefix("/") else { throw SupervisorError.untrustedExecutable("not an absolute path") }
        let real = url.resolvingSymlinksInPath()
        try checkOwnedFile(real, needExecutable: true) { SupervisorError.untrustedExecutable($0) }
        return real
    }

    public static func validateScript(_ url: URL, root: URL) throws -> URL {
        let real = url.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard real.path.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/") else { throw SupervisorError.untrustedScript("outside allowed root") }
        guard real.pathExtension == "js" || real.pathExtension == "mjs" else { throw SupervisorError.untrustedScript("not a .js/.mjs file") }
        try checkOwnedFile(real, needExecutable: false) { SupervisorError.untrustedScript($0) }
        return real
    }

    private static func checkOwnedFile(_ url: URL, needExecutable: Bool, _ err: (String) -> SupervisorError) throws {
        var st = stat()
        guard stat(url.path, &st) == 0 else { throw err("does not exist") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw err("not a regular file") }
        guard st.st_mode & 0o022 == 0 else { throw err("writable by group or others") }
        guard st.st_uid == 0 || st.st_uid == getuid() else { throw err("owned by another user") }
        if needExecutable, access(url.path, X_OK) != 0 { throw err("not executable") }
    }

    // MARK: - Adopt or start

    /// Reads the instance lock. Returns the running brain if its pid is alive.
    public static func liveBrain(lockFile: URL) -> (pid: Int32, port: Int, planner: String?)? {
        guard let d = try? Data(contentsOf: lockFile),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let pid = (obj["pid"] as? NSNumber)?.int32Value, pid > 0,
              let port = (obj["port"] as? NSNumber)?.intValue, port > 0 else { return nil }
        // kill(pid, 0): 0 = alive, EPERM = alive but someone else's (still counts as taken).
        if kill(pid, 0) == 0 || errno == EPERM { return (pid, port, obj["planner"] as? String) }
        return nil
    }

    /// Adopts a live brain or starts a new one and waits until it reports ready. Blocking; call off the main thread.
    public func ensureRunning(secret: String) throws -> Running {
        if let r = running, r.origin == .spawned, process?.isRunning == true { return r }
        if let live = Self.liveBrain(lockFile: config.lockFile) {
            let r = Running(pid: live.pid, port: live.port, origin: .adopted, planner: live.planner)
            lock.withLock { current = r }
            return r
        }
        return try spawn(secret: secret)
    }

    private func childEnvironment() throws -> [String: String] {
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "SKYDRIVE_BRAIN_PORT": String(config.port),
            "SKYDRIVE_BRAIN_LOCK": config.lockFile.path,
        ]
        for (k, v) in config.extraEnvironment {
            guard k.hasPrefix("SKYDRIVE_BRAIN_"), !k.uppercased().contains("SECRET"), !k.uppercased().contains("KEY") else { throw SupervisorError.badEnvironment(k) }
            env[k] = v
        }
        return env
    }

    private func spawn(secret: String) throws -> Running {
        let node = try Self.validateExecutable(config.nodeExecutable)
        let script = try Self.validateScript(config.script, root: config.allowedRoot)
        let p = Process()
        p.executableURL = node
        p.arguments = [script.path, "--secret-stdin"] + (config.providerLine != nil ? ["--provider-stdin"] : [])
        p.environment = try childEnvironment()
        p.currentDirectoryURL = config.allowedRoot
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice // brain logs carry no secrets, but the app does not keep them by default

        let ready = DispatchSemaphore(value: 0)
        let box = ReadyBox()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil; ready.signal(); return }
            if let line = box.append(chunk) {
                box.ready = line
                ready.signal()
            }
        }
        p.terminationHandler = { [weak self] proc in
            ready.signal()
            self?.exited(proc)
        }
        lock.withLock { stopping = false }
        // A child that dies before reading stdin must not kill the app with SIGPIPE: get EPIPE instead.
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try p.run()
        let provider = config.providerLine.map { $0.replacingOccurrences(of: "\n", with: " ") + "\n" } ?? ""
        do { try inPipe.fileHandleForWriting.write(contentsOf: Data((secret + "\n" + provider).utf8)) }
        catch { stop(); throw SupervisorError.exitedEarly(p.isRunning ? -1 : p.terminationStatus) }
        lock.withLock { process = p; stdinPipe = inPipe }

        if ready.wait(timeout: .now() + config.readyTimeout) == .timedOut {
            stop(); throw SupervisorError.readyTimeout
        }
        guard let line = box.ready, let port = line["port"] as? NSNumber else {
            let code = p.isRunning ? -1 : p.terminationStatus
            stop(); throw SupervisorError.exitedEarly(code)
        }
        let r = Running(pid: p.processIdentifier, port: port.intValue, origin: .spawned, planner: line["planner"] as? String)
        lock.withLock { current = r }
        return r
    }

    private func exited(_ proc: Process) {
        let (wasStopping, mine) = lock.withLock { () -> (Bool, Bool) in
            let mine = proc === process
            if mine { process = nil; stdinPipe = nil; current = nil }
            return (stopping, mine)
        }
        if mine, !wasStopping { onCrash?(proc.terminationStatus) }
    }

    /// Graceful stop of a brain this supervisor spawned: close stdin (the brain exits on EOF), SIGTERM,
    /// then SIGKILL after `stopGrace`. An adopted brain is only forgotten, never signalled.
    public func stop() {
        let (p, pipe) = lock.withLock { () -> (Process?, Pipe?) in
            stopping = true
            let r = (process, stdinPipe)
            if current?.origin == .adopted { current = nil }
            return r
        }
        guard let p else { return }
        try? pipe?.fileHandleForWriting.close()
        if p.isRunning { p.terminate() }
        let deadline = Date().addingTimeInterval(config.stopGrace)
        while p.isRunning, Date() < deadline { usleep(20_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        lock.withLock { process = nil; stdinPipe = nil; current = nil }
    }

    /// Test hook: kill the spawned brain as a crash would.
    func crashForTesting() { if let p = lock.withLock({ process }) { kill(p.processIdentifier, SIGKILL) } }
}

/// Collects stdout until the `brain_ready` line. Only that line is parsed; nothing is logged.
private final class ReadyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var _ready: [String: Any]?
    var ready: [String: Any]? { get { lock.withLock { _ready } } set { lock.withLock { _ready = newValue } } }
    func append(_ d: Data) -> [String: Any]? {
        lock.withLock {
            buffer.append(d)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], obj["event"] as? String == "brain_ready" { return obj }
            }
            if buffer.count > 64 * 1024 { buffer.removeAll() }
            return nil
        }
    }
}
