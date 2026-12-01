#if os(macOS)
import Foundation

/// A long-running ssh process that runs the remote agent.
public final class AgentProcess: @unchecked Sendable {
    /// Chunks from the remote stdout. The stream ends at end of file.
    public let stdout: AsyncStream<Data>
    /// Lines from the remote stderr.
    public let stderrLines: AsyncStream<String>

    private let process: Process
    private let stdinHandle: FileHandle
    private let lock = NSLock()
    private var exitStatus: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var stdinClosed = false

    init(executable: String, arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        let inP = Pipe(), outP = Pipe(), errP = Pipe()
        p.standardInput = inP
        p.standardOutput = outP
        p.standardError = errP
        process = p
        stdinHandle = inP.fileHandleForWriting

        let (outStream, outCont) = AsyncStream<Data>.makeStream()
        let (errStream, errCont) = AsyncStream<String>.makeStream()
        stdout = outStream
        stderrLines = errStream

        outP.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; outCont.finish() } else { outCont.yield(d) }
        }
        let splitter = LineSplitter()
        errP.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                if let rest = splitter.finish() { errCont.yield(rest) }
                errCont.finish()
            } else {
                for line in splitter.feed(d) { errCont.yield(line) }
            }
        }
        p.terminationHandler = { [weak self] proc in self?.finished(proc.terminationStatus) }
        SSHRunner.ignoreSIGPIPE()
        try p.run()
    }

    private func finished(_ status: Int32) {
        lock.lock()
        exitStatus = status
        let w = waiters
        waiters = []
        lock.unlock()
        for c in w { c.resume(returning: status) }
    }

    /// Write bytes to the remote stdin.
    public func write(_ data: Data) throws {
        lock.lock()
        let closed = stdinClosed
        lock.unlock()
        guard !closed else { throw SSHError(kind: .other, message: "The agent input is closed.") }
        try stdinHandle.write(contentsOf: data)
    }

    public func closeStdin() {
        lock.lock()
        let already = stdinClosed
        stdinClosed = true
        lock.unlock()
        if !already { try? stdinHandle.close() }
    }

    /// Stop the ssh process (SIGTERM).
    public func terminate() {
        if process.isRunning { process.terminate() }
    }

    public var isRunning: Bool { process.isRunning }

    /// Wait for the ssh process to end. Returns its exit status.
    public func waitForExit() async -> Int32 {
        await withCheckedContinuation { c in
            lock.lock()
            if let s = exitStatus {
                lock.unlock()
                c.resume(returning: s)
            } else {
                waiters.append(c)
                lock.unlock()
            }
        }
    }
}

final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func feed(_ d: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        buffer.append(d)
        var lines: [String] = []
        while let i = buffer.firstIndex(of: 0x0a) {
            lines.append(String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self))
            buffer = Data(buffer[(i + 1)...])
        }
        return lines
    }

    func finish() -> String? {
        lock.lock(); defer { lock.unlock() }
        defer { buffer = Data() }
        return buffer.isEmpty ? nil : String(decoding: buffer, as: UTF8.self)
    }
}
#endif
