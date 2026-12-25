import Foundation

/// Holds the running child so it can be stopped from anywhere, including while
/// the code that started it is blocked reading its output.
public final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    public init() {}

    func set(_ process: Process?) {
        lock.lock(); defer { lock.unlock() }
        self.process = process
        if cancelled, let process, process.isRunning { process.terminate() }
    }

    public func terminate() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }

    public var wasCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        cancelled = false
    }
}

enum Subprocess {
    struct Output {
        let status: Int32
        let stdout: Data
        let stderr: String
    }

    // Writing to a child that has already exited raises SIGPIPE, whose default
    // action would take the whole app down with it.
    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    /// Run to completion without blocking the caller's executor.
    ///
    /// stdout, stderr and stdin are each serviced on their own thread: a child
    /// that fills one pipe while we wait on another would otherwise deadlock.
    static func run(_ executable: URL, _ arguments: [String], stdin: Data? = nil,
                    box: ProcessBox,
                    onStdout: (@Sendable (Data) -> Void)? = nil) async throws -> Output {
        _ = ignoreSIGPIPE
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let out = Pipe(), err = Pipe(), input = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = stdin == nil ? FileHandle.nullDevice : input

                do { try process.run() } catch {
                    continuation.resume(throwing: error)
                    return
                }
                box.set(process)

                let group = DispatchGroup()
                var stderrData = Data()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    stderrData = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                if let stdin {
                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        try? input.fileHandleForWriting.write(contentsOf: stdin)
                        try? input.fileHandleForWriting.close()
                        group.leave()
                    }
                }

                var collected = Data()
                let reader = out.fileHandleForReading
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    if let onStdout { onStdout(chunk) } else { collected.append(chunk) }
                }
                process.waitUntilExit()
                group.wait()
                box.set(nil)

                continuation.resume(returning: Output(
                    status: process.terminationStatus,
                    stdout: collected,
                    stderr: (String(data: stderrData, encoding: .utf8) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
    }
}

public enum Shell {
    /// Quote for a POSIX shell, so the string arrives as exactly one word.
    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

public enum RelativePath {
    /// Whether a path is safe to hand to something that will move or delete
    /// it: strictly inside the library, nothing that can climb out of it.
    public static func isSafe(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0 == ".." || $0 == "." || $0.isEmpty }
    }
}
