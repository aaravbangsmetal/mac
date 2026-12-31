import Darwin
import Foundation

public struct ShellResult: Sendable, Equatable {
    public let exitCode: Int32
    public let output: String
    public let timedOut: Bool
    public let launchFailed: Bool

    public init(exitCode: Int32, output: String, timedOut: Bool, launchFailed: Bool = false) {
        self.exitCode = exitCode
        self.output = output
        self.timedOut = timedOut
        self.launchFailed = launchFailed
    }
}

/// Runs a shell command with `/bin/zsh -lc`, merging stderr into stdout,
/// capping output in memory and terminating the process on timeout. Commands
/// run off the main actor; the command text and its output are never logged.
public enum ShellRunner {
    public static let defaultTimeoutMilliseconds: Double = 15_000
    public static let maxTimeoutMilliseconds: Double = 60_000
    public static let minTimeoutMilliseconds: Double = 1
    public static let outputLimit = OutputCapper.defaultLimit

    public static func clampedTimeout(milliseconds: Double?) -> TimeInterval {
        let ms = milliseconds ?? defaultTimeoutMilliseconds
        guard ms.isFinite else { return defaultTimeoutMilliseconds / 1000 }
        let clamped = min(max(ms, minTimeoutMilliseconds), maxTimeoutMilliseconds)
        return clamped / 1000
    }

    public static func run(command: String, timeoutMilliseconds: Double? = nil) async -> ShellResult {
        let timeout = clampedTimeout(milliseconds: timeoutMilliseconds)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runSync(command: command, timeout: timeout))
            }
        }
    }

    private static func runSync(command: String, timeout: TimeInterval) -> ShellResult {
        let box = ProcessBox()
        let process = box.process
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
        } catch {
            return ShellResult(exitCode: -1, output: "", timedOut: false, launchFailed: true)
        }
        // Close our copy of the write end so reading sees EOF as soon as the
        // command (and any children holding the pipe) exits.
        try? pipe.fileHandleForWriting.close()

        let handle = pipe.fileHandleForReading
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let deadline = Date().addingTimeInterval(timeout)
        var buffer = BoundedOutputBuffer(limit: outputLimit)
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var timedOut = false
        var sawEOF = false
        var exitedAt: Date?

        func drain() {
            while true {
                let count = chunk.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return read(fd, base, raw.count)
                }
                if count > 0 {
                    buffer.append(Data(chunk[0..<count]))
                } else if count == 0 {
                    sawEOF = true
                    return
                } else {
                    let code = errno
                    if code == EINTR { continue }
                    if code == EAGAIN || code == EWOULDBLOCK { return }
                    sawEOF = true
                    return
                }
            }
        }

        while true {
            drain()
            if sawEOF { break }
            let now = Date()
            if process.isRunning {
                exitedAt = nil
            } else if let exitedAt {
                // The shell is gone; a leftover background child may still hold
                // the pipe open, so stop draining shortly after the shell exits.
                if now.timeIntervalSince(exitedAt) >= 0.15 {
                    drain()
                    break
                }
            } else {
                exitedAt = now
            }
            if now >= deadline {
                if process.isRunning {
                    timedOut = true
                }
                break
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remainingMs = max(1, Int(deadline.timeIntervalSince(now) * 1000))
            let slice = Int32(min(remainingMs, 50))
            let ready = poll(&descriptor, 1, slice)
            if ready < 0 && errno != EINTR {
                break
            }
        }

        if timedOut {
            box.markTimedOut()
            if process.isRunning {
                process.terminate()
            }
            let pid = process.processIdentifier
            // Give zsh a short moment to exit, then force kill so the call
            // returns promptly even if the shell ignores SIGTERM.
            let killDeadline = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < killDeadline {
                usleep(10_000)
            }
            if process.isRunning && pid > 0 {
                kill(pid, SIGKILL)
            }
        }
        try? handle.close()
        process.waitUntilExit()

        let didTimeOut = timedOut || box.didTimeOut
        let exitCode: Int32 = didTimeOut ? -1 : process.terminationStatus
        return ShellResult(exitCode: exitCode, output: buffer.finalize(), timedOut: didTimeOut)
    }
}

/// Shared flag between the reader thread and the timeout watchdog.
private final class ProcessBox: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private var timedOut = false

    func markTimedOut() {
        lock.lock()
        timedOut = true
        lock.unlock()
    }

    var didTimeOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }
}
