import Contract
import Darwin
import Foundation

// MARK: - Launch Configuration

public struct SubprocessLaunchConfig: Equatable, Sendable {
    public var executableURL: URL
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: URL?
    public var autoRestart: Bool
    public var restartBackoffBase: TimeInterval
    public var maxRestartBackoff: TimeInterval

    public init(
        executableURL: URL,
        arguments: [String],
        environment: [String: String] = SubprocessEnvironment.build(),
        workingDirectory: URL? = nil,
        autoRestart: Bool = true,
        restartBackoffBase: TimeInterval = 0.25,
        maxRestartBackoff: TimeInterval = 5.0
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.autoRestart = autoRestart
        self.restartBackoffBase = restartBackoffBase
        self.maxRestartBackoff = maxRestartBackoff
    }

    /// Standard launch config for the real Python engine (`python -u -m sayless.helper --no-auto-camera`).
    public static func realEngine(
        pythonURL: URL = SaylessAppPaths.venvPythonURL,
        pythonPath: String? = Bundle.main.resourceURL?.appendingPathComponent("python").path,
        saylessHome: URL? = nil,
        autoRestart: Bool = true
    ) -> SubprocessLaunchConfig {
        SubprocessLaunchConfig(
            executableURL: pythonURL,
            arguments: ["-u", "-m", "sayless.helper", "--no-auto-camera"],
            environment: SubprocessEnvironment.build(pythonPath: pythonPath, saylessHome: saylessHome),
            autoRestart: autoRestart
        )
    }

    /// Launch config for `scripts/fake_helper.py` in engine mode.
    public static func fakeEngine(
        scriptURL: URL,
        pythonURL: URL = URL(fileURLWithPath: "/usr/bin/python3"),
        fast: Bool = false,
        cameraState: CameraState = .on,
        autoRestart: Bool = true
    ) -> SubprocessLaunchConfig {
        var args = ["-u", scriptURL.path, "--camera", cameraState.rawValue]
        if fast { args.append("--fast") }
        return SubprocessLaunchConfig(
            executableURL: pythonURL,
            arguments: args,
            environment: SubprocessEnvironment.build(),
            autoRestart: autoRestart
        )
    }
}

// MARK: - Low-Level JSON-Lines Subprocess Runner

private final class JSONLineSubprocess {
    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let writeQueue = DispatchQueue(label: "com.sayless.subprocess.stdin")
    private let readGroup = DispatchGroup()
    private let stateLock = NSLock()
    private var stdinClosed = false
    private var didNotifyExit = false

    private static let ignoreSigPipeOnce: Void = {
        Darwin.signal(SIGPIPE, SIG_IGN)
    }()

    var processIdentifier: Int32 {
        process.processIdentifier
    }

    var isRunning: Bool {
        process.isRunning
    }

    init(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL?,
        onStdoutLine: @escaping (String) -> Void,
        onStderrLine: @escaping (String) -> Void,
        onExit: @escaping (Int32) -> Void
    ) throws {
        _ = Self.ignoreSigPipeOnce

        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        proc.environment = environment
        if let workingDirectory {
            proc.currentDirectoryURL = workingDirectory
        }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe

        try proc.run()

        // Close parent's copies of the child ends so EOF is delivered cleanly.
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        // Dedicated background readers for stdout and stderr.
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { self?.readGroup.leave() }
            Self.readLines(from: outPipe.fileHandleForReading, onLine: onStdoutLine)
            try? outPipe.fileHandleForReading.close()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { self?.readGroup.leave() }
            Self.readLines(from: errPipe.fileHandleForReading, onLine: onStderrLine)
            try? errPipe.fileHandleForReading.close()
        }

        proc.terminationHandler = { [weak self] terminated in
            guard let self else { return }
            let status = terminated.terminationStatus
            // Wait for stdout/stderr readers to drain all remaining buffered lines before signaling exit.
            self.readGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) { [weak self] in
                guard let self else { return }
                self.closeStdin()
                let shouldFire: Bool = {
                    self.stateLock.lock()
                    defer { self.stateLock.unlock() }
                    if self.didNotifyExit { return false }
                    self.didNotifyExit = true
                    return true
                }()
                if shouldFire {
                    onExit(status)
                }
            }
        }
    }

    func writeLine(_ line: String) {
        let payload = Data((line + "\n").utf8)
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let closed = self.stdinClosed
            self.stateLock.unlock()
            guard !closed else { return }

            let fd = self.stdinPipe.fileHandleForWriting.fileDescriptor
            guard fd >= 0 else { return }

            payload.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var totalWritten = 0
                while totalWritten < payload.count {
                    let written = Darwin.write(fd, base.advanced(by: totalWritten), payload.count - totalWritten)
                    if written > 0 {
                        totalWritten += written
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    func closeStdin() {
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let alreadyClosed = self.stdinClosed
            self.stdinClosed = true
            self.stateLock.unlock()
            guard !alreadyClosed else { return }
            try? self.stdinPipe.fileHandleForWriting.close()
        }
    }

    func terminateGracefully(gracePeriod: TimeInterval = 0.35) {
        closeStdin()
        let deadline = Date().addingTimeInterval(gracePeriod)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            process.terminate()
            let killDeadline = Date().addingTimeInterval(0.35)
            while process.isRunning && Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
    }

    private static func readLines(from handle: FileHandle, onLine: (String) -> Void) {
        let fd = handle.fileDescriptor
        guard fd >= 0 else { return }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                buffer.append(chunk, count: count)
                while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[buffer.startIndex..<newlineIndex]
                    buffer.removeSubrange(buffer.startIndex...newlineIndex)
                    if var line = String(data: lineData, encoding: .utf8) {
                        if line.hasSuffix("\r") {
                            line.removeLast()
                        }
                        if !line.isEmpty {
                            onLine(line)
                        }
                    }
                }
            } else if count == 0 {
                // EOF: flush any trailing partial line.
                if !buffer.isEmpty, var line = String(data: buffer, encoding: .utf8) {
                    if line.hasSuffix("\r") { line.removeLast() }
                    if !line.isEmpty { onLine(line) }
                }
                break
            } else {
                if errno == EINTR {
                    continue
                }
                break
            }
        }
    }
}

// MARK: - SubprocessEngineClient

/// Runs the Python engine (real `sayless.helper` or `scripts/fake_helper.py`) as a subprocess
/// speaking JSON lines over stdin/stdout, isolating stderr, and auto-restarting with exponential
/// backoff on unexpected crashes.
public final class SubprocessEngineClient: EngineClientProtocol {
    public var onMessage: ((EngineToApp) -> Void)?
    public var onExit: ((Int32) -> Void)?
    public var onStderr: ((String) -> Void)?
    public var onDecodeError: ((String, Error) -> Void)?
    public var onRestarted: (() -> Void)?

    public let config: SubprocessLaunchConfig

    private let lock = NSLock()
    private let restartQueue = DispatchQueue(label: "com.sayless.engine.restart")
    private var subprocess: JSONLineSubprocess?
    private var manuallyStopped = false
    private var restartAttempt = 0
    private var pendingRestartWorkItem: DispatchWorkItem?
    private var generation: UInt64 = 0

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return subprocess?.isRunning ?? false
    }

    public var currentPID: Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard let proc = subprocess, proc.isRunning else { return nil }
        return proc.processIdentifier
    }

    public init(config: SubprocessLaunchConfig) {
        self.config = config
    }

    deinit {
        stop()
    }

    public func start() throws {
        lock.lock()
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil
        manuallyStopped = false
        restartAttempt = 0
        let existing = subprocess
        lock.unlock()

        if let existing, existing.isRunning {
            return
        }

        try spawnSubprocess()
    }

    public func send(_ message: AppToEngine) {
        let line: String
        do {
            line = try message.encodeLine()
        } catch {
            onDecodeError?("encode:\(message)", error)
            return
        }

        lock.lock()
        let proc = subprocess
        lock.unlock()
        proc?.writeLine(line)
    }

    public func stop() {
        lock.lock()
        manuallyStopped = true
        generation &+= 1
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil
        let proc = subprocess
        subprocess = nil
        lock.unlock()

        guard let proc else { return }
        if let quitLine = try? AppToEngine.quit.encodeLine() {
            proc.writeLine(quitLine)
        }
        proc.terminateGracefully(gracePeriod: 0.25)
    }

    private func spawnSubprocess() throws {
        lock.lock()
        generation &+= 1
        let expectedGen = generation
        lock.unlock()

        let proc = try JSONLineSubprocess(
            executableURL: config.executableURL,
            arguments: config.arguments,
            environment: config.environment,
            workingDirectory: config.workingDirectory,
            onStdoutLine: { [weak self] line in
                self?.handleStdoutLine(line, generation: expectedGen)
            },
            onStderrLine: { [weak self] line in
                self?.onStderr?(line)
            },
            onExit: { [weak self] status in
                self?.handleSubprocessExit(status: status, generation: expectedGen)
            }
        )

        lock.lock()
        if generation == expectedGen && !manuallyStopped {
            self.subprocess = proc
            lock.unlock()
        } else {
            lock.unlock()
            proc.terminateGracefully(gracePeriod: 0.1)
        }
    }

    private func handleStdoutLine(_ line: String, generation expectedGen: UInt64) {
        lock.lock()
        let valid = (generation == expectedGen && !manuallyStopped)
        lock.unlock()
        guard valid else { return }

        do {
            let message = try EngineToApp.decodeLine(line)
            if case .ready = message {
                lock.lock()
                restartAttempt = 0
                lock.unlock()
            }
            onMessage?(message)
        } catch {
            onDecodeError?(line, error)
        }
    }

    private func handleSubprocessExit(status: Int32, generation expectedGen: UInt64) {
        lock.lock()
        guard generation == expectedGen else {
            lock.unlock()
            return
        }
        subprocess = nil
        let shouldRestart = config.autoRestart && !manuallyStopped
        let attempt = restartAttempt
        if shouldRestart {
            restartAttempt += 1
        }
        lock.unlock()

        onExit?(status)

        guard shouldRestart else { return }

        let delay = min(
            config.maxRestartBackoff,
            config.restartBackoffBase * pow(2.0, Double(attempt))
        )

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stopped = self.manuallyStopped
            self.lock.unlock()
            guard !stopped else { return }

            do {
                try self.spawnSubprocess()
                self.onRestarted?()
            } catch {
                self.onStderr?("Engine restart failed: \(error)")
            }
        }

        lock.lock()
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = workItem
        lock.unlock()

        restartQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }
}

// MARK: - SubprocessTrainerClient

/// Runs the Python trainer (`sayless.train_worker` or `scripts/fake_helper.py --trainer`)
/// as a subprocess speaking JSON lines over stdin/stdout.
public final class SubprocessTrainerClient: TrainerClientProtocol {
    public enum Mode: Equatable, Sendable {
        case real(pythonURL: URL, pythonPath: String?, saylessHome: URL?)
        case fake(scriptURL: URL, pythonURL: URL, fast: Bool, verdict: String?)
    }

    public var onMessage: ((TrainerToApp) -> Void)?
    public var onExit: ((Int32) -> Void)?
    public var onStderr: ((String) -> Void)?
    public var onDecodeError: ((String, Error) -> Void)?

    public let mode: Mode
    public let workingDirectory: URL?

    private let lock = NSLock()
    private var subprocess: JSONLineSubprocess?
    private var generation: UInt64 = 0

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return subprocess?.isRunning ?? false
    }

    public init(
        mode: Mode = .real(
            pythonURL: SaylessAppPaths.venvPythonURL,
            pythonPath: Bundle.main.resourceURL?.appendingPathComponent("python").path,
            saylessHome: nil
        ),
        workingDirectory: URL? = nil
    ) {
        self.mode = mode
        self.workingDirectory = workingDirectory
    }

    deinit {
        stop()
    }

    public func start(
        run: String,
        mode profile: ModelProfile,
        visual: String?,
        adapter: String?,
        action: TrainerAction
    ) throws {
        stop()

        let executableURL: URL
        var arguments: [String]
        let environment: [String: String]

        switch self.mode {
        case .real(let pythonURL, let pythonPath, let saylessHome):
            executableURL = pythonURL
            arguments = [
                "-u", "-m", "sayless.train_worker",
                "--run", run,
                "--mode", profile.rawValue,
                "--do", action.rawValue,
            ]
            if let visual { arguments += ["--visual", visual] }
            if let adapter { arguments += ["--adapter", adapter] }
            environment = SubprocessEnvironment.build(pythonPath: pythonPath, saylessHome: saylessHome)

        case .fake(let scriptURL, let pythonURL, let fast, let verdict):
            executableURL = pythonURL
            arguments = [
                "-u", scriptURL.path,
                "--trainer",
                "--run", run,
                "--mode", profile.rawValue,
                "--do", action.rawValue,
            ]
            if let visual { arguments += ["--visual", visual] }
            if let adapter { arguments += ["--adapter", adapter] }
            if fast { arguments.append("--fast") }
            if let verdict { arguments += ["--verdict", verdict] }
            environment = SubprocessEnvironment.build()
        }

        lock.lock()
        generation &+= 1
        let expectedGen = generation
        lock.unlock()

        let proc = try JSONLineSubprocess(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            onStdoutLine: { [weak self] line in
                self?.handleStdoutLine(line, generation: expectedGen)
            },
            onStderrLine: { [weak self] line in
                self?.onStderr?(line)
            },
            onExit: { [weak self] status in
                self?.handleExit(status: status, generation: expectedGen)
            }
        )

        lock.lock()
        if generation == expectedGen {
            self.subprocess = proc
            lock.unlock()
        } else {
            lock.unlock()
            proc.terminateGracefully(gracePeriod: 0.1)
        }
    }

    public func send(_ message: AppToTrainer) {
        lock.lock()
        let proc = subprocess
        lock.unlock()
        proc?.writeLine(message.encodeLine())
    }

    public func stop() {
        lock.lock()
        generation &+= 1
        let proc = subprocess
        subprocess = nil
        lock.unlock()

        guard let proc else { return }
        proc.writeLine(AppToTrainer.stop.encodeLine())
        proc.terminateGracefully(gracePeriod: 0.35)
    }

    private func handleStdoutLine(_ line: String, generation expectedGen: UInt64) {
        lock.lock()
        let valid = (generation == expectedGen)
        lock.unlock()
        guard valid else { return }

        do {
            let msg = try TrainerToApp.decodeLine(line)
            onMessage?(msg)
        } catch {
            onDecodeError?(line, error)
        }
    }

    private func handleExit(status: Int32, generation expectedGen: UInt64) {
        lock.lock()
        guard generation == expectedGen else {
            lock.unlock()
            return
        }
        subprocess = nil
        lock.unlock()
        onExit?(status)
    }
}
