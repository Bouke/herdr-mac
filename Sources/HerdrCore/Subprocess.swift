import Foundation

/// Runs a program without a thread waiting for it: its output and its end come as events.
/// Waiting for one (`waitUntilExit`, `readDataToEndOfFile`) on Swift's shared threads held a
/// thread for as long as the program ran, and for good when the wait never returned: after a
/// handful, nothing that ran on those threads (every `Task`) ran at all.
public enum Subprocess {
    public struct Output: Sendable {
        public let code: Int32
        public let stdout: Data
        public let stderr: Data
        public var text: String { String(decoding: stdout, as: UTF8.self) }
    }

    public enum Failure: Error, Sendable, CustomStringConvertible {
        case cantRun(String)
        /// Ended for taking too long; also when a program it started kept its output open.
        case timedOut(seconds: Double)

        public var description: String {
            switch self {
            case .cantRun(let why): why
            case .timedOut(let seconds): "timed out after \(Int(seconds * 1000)) ms"
            }
        }
    }

    /// Runs `executable` with `args`; `done` comes once, on `queue`. Without stdin.
    public static func run(_ executable: String, _ args: [String], environment: [String: String]? = nil, cwd: String? = nil,
                           timeout: Double? = nil, on queue: DispatchQueue,
                           done: @escaping (Result<Output, Failure>) -> Void) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        if let environment { p.environment = environment }
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice

        /// This run's state, only touched on `queue`.
        final class Run { var out = Data(), err = Data(), open = 3, settled = false, timedOut = false }
        let run = Run()
        func settle() {
            guard !run.settled else { return }
            run.settled = true
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            if run.timedOut { done(.failure(.timedOut(seconds: timeout ?? 0))); return }
            done(.success(Output(code: p.terminationStatus, stdout: run.out, stderr: run.err)))
        }
        // Done once both outputs are at their end and the program has ended.
        func ended() { run.open -= 1; if run.open == 0 { settle() } }
        for (pipe, isOut) in [(out, true), (err, false)] {
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                queue.async {
                    if data.isEmpty { ended() } else if isOut { run.out.append(data) } else { run.err.append(data) }
                }
            }
        }
        p.terminationHandler = { _ in queue.async { ended() } }
        do { try p.run() } catch {
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            queue.async { done(.failure(.cantRun("can't run \(executable): \(error.localizedDescription)"))) }
            return
        }
        guard let timeout else { return }
        queue.asyncAfter(deadline: .now() + timeout) {
            guard !run.settled else { return }
            run.timedOut = true
            if p.isRunning { p.terminate() }
            // A program it started may keep its output open: don't wait for that.
            queue.asyncAfter(deadline: .now() + 1) { settle() }
        }
    }

    /// The same, awaited.
    public static func run(_ executable: String, _ args: [String], environment: [String: String]? = nil, cwd: String? = nil,
                           timeout: Double? = nil) async throws(Failure) -> Output {
        let queue = DispatchQueue(label: "herdr-mac.subprocess")
        let result = await withCheckedContinuation { (c: CheckedContinuation<Result<Output, Failure>, Never>) in
            run(executable, args, environment: environment, cwd: cwd, timeout: timeout, on: queue) { c.resume(returning: $0) }
        }
        return try result.get()
    }
}
