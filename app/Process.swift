import Foundation

/// A supervised child process (worker.py / coach.py) that speaks JSON lines on stdout.
/// Restarts itself with backoff if it crashes; drops audio instead of growing memory
/// when the child can't keep up.
final class LineProcess {
    struct Spec {
        let python: String
        let script: String
        let args: [String]
        let cwd: String
        let log: String
    }

    let name: String
    var onEvent: (([String: Any]) -> Void)?
    var onState: ((String) -> Void)?           // crash / restart messages for the UI
    var onLaunch: (() -> Void)?                // after every (re)start
    var maxPendingBytes = 6 * 1024 * 1024      // ~90 s of 2-channel 16 kHz audio

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var spec: Spec?
    private var intentionalStop = false
    private var restartTimes: [Date] = []
    private let writeQueue = DispatchQueue(label: "zc.child.write")
    private let lock = NSLock()
    private var pendingBytes = 0
    private var handleForWrites: FileHandle?
    private(set) var droppedBytes = 0

    init(name: String) { self.name = name }

    var isRunning: Bool { process?.isRunning == true }

    func start(_ spec: Spec) throws {
        self.spec = spec
        intentionalStop = false
        restartTimes = []
        try launch()
    }

    /// Stop and start again with the same spec (or a new one).
    func restart(_ newSpec: Spec? = nil) {
        if let s = newSpec { spec = s }
        stop()
        intentionalStop = false
        do { try launch() } catch { onState?("cannot start \(name): \(error.localizedDescription)") }
    }

    func stop() {
        intentionalStop = true
        lock.lock()
        let h = handleForWrites
        handleForWrites = nil
        lock.unlock()
        try? h?.close()
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        stdinHandle = nil
    }

    private func launch() throws {
        guard let spec else { return }
        guard FileManager.default.isExecutableFile(atPath: spec.python) else {
            throw NSError(domain: "InterviewCopilot", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Python env not found (\(spec.python)). Run ./setup.sh"])
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: spec.python)
        p.arguments = ["-u", spec.script] + spec.args
        p.currentDirectoryURL = URL(fileURLWithPath: spec.cwd)
        var env = ProcessInfo.processInfo.environment
        // Never inherit another Claude session's routing/credentials (e.g. when launched from a
        // Claude Code terminal): the coach must use the CLI's own claude.ai login (subscription).
        for k in env.keys where k.hasPrefix("ANTHROPIC_") || k.hasPrefix("CLAUDE") { env[k] = nil }
        // GUI apps get a minimal PATH; make sure `claude` (Homebrew / ~/.local/bin) is found.
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        if !FileManager.default.fileExists(atPath: spec.log) {
            FileManager.default.createFile(atPath: spec.log, contents: nil)
        }
        let logHandle = try FileHandle(forWritingTo: URL(fileURLWithPath: spec.log))
        logHandle.seekToEndOfFile()
        p.standardError = logHandle

        let splitter = LineSplitter { [weak self] obj in
            DispatchQueue.main.async { self?.onEvent?(obj) }
        }
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { splitter.consume(d) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.handleExit(proc) }
        }
        try p.run()
        process = p
        stdinHandle = inPipe.fileHandleForWriting
        lock.lock()
        handleForWrites = inPipe.fileHandleForWriting
        pendingBytes = 0
        lock.unlock()
        onLaunch?()
    }

    private func handleExit(_ proc: Process) {
        guard proc === process else { return }     // an older process we already replaced
        process = nil
        stdinHandle = nil
        lock.lock(); handleForWrites = nil; lock.unlock()
        if intentionalStop { return }
        let now = Date()
        restartTimes = restartTimes.filter { now.timeIntervalSince($0) < 180 }
        if restartTimes.count >= 5 {
            onState?("\(name) keeps crashing (exit \(proc.terminationStatus)) — see \(name).log; menu CC → Restart")
            return
        }
        restartTimes.append(now)
        let delay = pow(2.0, Double(restartTimes.count - 1))
        onState?("\(name) exited (\(proc.terminationStatus)); restarting in \(Int(delay)) s…")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.intentionalStop, self.process == nil else { return }
            do { try self.launch() } catch { self.onState?("cannot restart \(self.name): \(error.localizedDescription)") }
        }
    }

    // MARK: writing

    func write(_ data: Data, droppable: Bool = false) {
        lock.lock()
        if handleForWrites == nil || (droppable && pendingBytes > maxPendingBytes) {
            if droppable { droppedBytes += data.count }
            lock.unlock()
            return
        }
        pendingBytes += data.count
        lock.unlock()
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let h = self.handleForWrites
            self.lock.unlock()
            if let h { try? h.write(contentsOf: data) }   // SIGPIPE is ignored app-wide; errors are dropped
            self.lock.lock()
            self.pendingBytes -= data.count
            self.lock.unlock()
        }
    }

    /// Worker framing: [channel][uint32 LE length][payload]
    func writeFrame(channel: UInt8, _ payload: Data, droppable: Bool = true) {
        var d = Data([channel])
        var n = UInt32(payload.count).littleEndian
        d.append(Data(bytes: &n, count: 4))
        d.append(payload)
        write(d, droppable: droppable)
    }

    func writeControl(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        writeFrame(channel: 255, d, droppable: false)
    }

    func writeJSON(_ obj: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        write(d)
    }
}

/// Splits a byte stream into JSON objects, one per line. One instance per child process.
final class LineSplitter {
    private var buffer = Data()
    private let lock = NSLock()
    private let onObject: ([String: Any]) -> Void

    init(_ onObject: @escaping ([String: Any]) -> Void) { self.onObject = onObject }

    func consume(_ d: Data) {
        lock.lock()
        buffer.append(d)
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer.subdata(in: buffer.startIndex..<nl))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        if buffer.count > 4 * 1024 * 1024 { buffer.removeAll() }   // garbage without newlines
        lock.unlock()
        for line in lines {
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { onObject(obj) }
        }
    }
}
