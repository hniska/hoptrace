#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Dispatch
import HopTraceEngine

// hoptrace-agent --stdio --run-id <id> --run-dir <dir> --lease <s> --max-duration <s>
// Speaks the AgentWire protocol on stdin and stdout. stderr is for log text only.

let agentVersion = "0.1.0"

func log(_ text: String) {
    let line = Array("hoptrace-agent: \(text)\n".utf8)
    _ = line.withUnsafeBytes { write(2, $0.baseAddress, $0.count) }
}

func fail(_ text: String, code: Int32) -> Never {
    log(text)
    exit(code)
}

struct Options {
    var runID = ""
    var runDir = ""
    var lease = 30.0
    var maxDuration = 86400.0
}

func parseOptions() -> Options {
    var o = Options()
    var stdio = false
    var args = CommandLine.arguments.dropFirst()
    func value(_ name: String) -> String {
        guard let v = args.popFirst() else { fail("missing value for \(name)", code: 2) }
        return v
    }
    func number(_ name: String) -> Double {
        guard let d = Double(value(name)), d > 0, d.isFinite else { fail("bad value for \(name)", code: 2) }
        return d
    }
    while let a = args.popFirst() {
        switch a {
        case "--stdio": stdio = true
        case "--run-id": o.runID = value(a)
        case "--run-dir": o.runDir = value(a)
        case "--lease": o.lease = number(a)
        case "--max-duration": o.maxDuration = number(a)
        default: fail("unknown argument: \(a)", code: 2)
        }
    }
    if !stdio { fail("--stdio is required", code: 2) }
    if o.runID.isEmpty { fail("--run-id is required", code: 2) }
    if o.runDir.isEmpty { fail("--run-dir is required", code: 2) }
    return o
}

func cString(_ chars: [CChar]) -> String {
    String(decoding: chars.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// Absolute path of this executable.
func executablePath() -> String? {
    #if os(Linux)
    var buf = [CChar](repeating: 0, count: 4096)
    let n = readlink("/proc/self/exe", &buf, buf.count - 1)
    guard n > 0 else { return nil }
    buf[n] = 0
    let path = cString(buf)
    return path.hasSuffix(" (deleted)") ? nil : path
    #else
    var size = UInt32(0)
    _ = _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size) + 1)
    guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
    var real = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
    guard realpath(buf, &real) != nil else { return cString(buf) }
    return cString(real)
    #endif
}

func sha256OfFile(_ path: String) -> String? {
    let fd = open(path, O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var hasher = PortableSHA256()
    var buf = [UInt8](repeating: 0, count: 1 << 16)
    while true {
        let n = read(fd, &buf, buf.count)
        if n < 0 {
            if errno == EINTR { continue }
            return nil
        }
        if n == 0 { break }
        buf.withUnsafeBytes { hasher.update(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
    }
    return PortableSHA256.hex(hasher.finalize())
}

func writePIDFile(dir: String) {
    mkdir(dir, 0o700)
    let path = dir + "/agent.pid"
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard fd >= 0 else { fail("cannot write \(path): errno \(errno)", code: 1) }
    let text = Array("\(getpid())\n".utf8)
    let n = write(fd, text, text.count)
    close(fd)
    if n != text.count { fail("cannot write \(path)", code: 1) }
}

func icmpPermitted() -> Bool {
    #if os(Linux)
    if geteuid() == 0 { return true }
    guard let text = readSmallFile("/proc/sys/net/ipv4/ping_group_range") else { return false }
    let parts = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).compactMap { UInt64($0) }
    guard parts.count == 2 else { return false }
    let gid = UInt64(getegid())
    return parts[0] <= gid && gid <= parts[1]
    #else
    return true
    #endif
}

func readSmallFile(_ path: String) -> String? {
    let fd = open(path, O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var buf = [UInt8](repeating: 0, count: 256)
    let n = read(fd, &buf, buf.count)
    return n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : nil
}

/// Writes all bytes to stdout. False on a broken pipe or another error.
func writeAll(_ bytes: [UInt8]) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let n = bytes[offset...].withUnsafeBytes { write(1, $0.baseAddress, $0.count) }
        if n < 0 {
            if errno == EINTR { continue }
            return false
        }
        offset += n
    }
    return true
}

func osName() -> String {
    #if os(Linux)
    "linux"
    #else
    "macos"
    #endif
}

func archName() -> String {
    #if arch(x86_64)
    "x86_64"
    #elseif arch(arm64)
    "aarch64"
    #else
    "unknown"
    #endif
}

signal(SIGPIPE, SIG_IGN)
let options = parseOptions()

// 1. Hash the own binary, 2. delete it, 3. write the PID file, 4. write the magic value.
let exePath = executablePath()
let binaryHash = exePath.flatMap(sha256OfFile)
if let exePath { unlink(exePath) }
writePIDFile(dir: options.runDir)
guard writeAll(AgentWire.magic) else { fail("cannot write to stdout", code: 1) }

let dispatcher = ProbeDispatcher()
let runtime = AgentRuntime(
    runID: options.runID, lease: options.lease, maxDuration: options.maxDuration, prober: dispatcher,
    info: AgentRuntime.Info(agentVersion: agentVersion, os: osName(), arch: archName(), pid: getpid(),
                            icmpPermitted: icmpPermitted(), binarySHA256: binaryHash),
    write: { writeAll(AgentWire.encode($0)) },
    shutdownProber: { dispatcher.stop() },
    onFinish: { exit(0) })

// Reader thread: blocks on stdin.
DispatchQueue(label: "hoptrace.agent.stdin").async {
    var buf = [UInt8](repeating: 0, count: 1 << 16)
    while true {
        let n = read(0, &buf, buf.count)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        runtime.handleInput(buf[0..<n])
    }
    runtime.inputEnded()
}

// Timer loop. After the end starts, wait at most 3 s for the bye frame, then exit.
var finishingTicks = 0
while true {
    usleep(250_000)
    runtime.checkTimers()
    if runtime.isFinishing {
        finishingTicks += 1
        if finishingTicks > 12 { exit(0) }
    }
}
