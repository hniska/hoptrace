#if os(macOS)
import Foundation

public struct SSHResult: Sendable, Equatable {
    public var stdout: String
    public var stderr: String
    public var status: Int32
}

/// What `detect` found on the remote host.
public struct RemoteInfo: Sendable, Equatable {
    public var os: String
    public var osVersion: String
    public var cpu: String
    /// Unprivileged ICMP echo is allowed for the user (Linux: ping_group_range; macOS: always).
    public var icmpPermitted: Bool
    /// The process has CAP_NET_RAW (Linux only).
    public var capNetRaw: Bool
    public var tools: [String]
    /// `sha256sum` or `shasum`, if present.
    public var hashTool: String?
    /// First base directory that is writable and allows execution.
    public var baseDir: String?
    /// Set for a Windows host. Windows hosts run the PowerShell agent (no upload).
    public var windows: WindowsInfo?
    /// The SSH user on the host (`id -un`), if detect found it.
    public var user: String?
    /// `net.ipv4.ping_group_range` of a Linux host, for example "1 0", if detect found it.
    public var pingGroupRange: String?

    public var isWindows: Bool { windows != nil }

    /// The protocol that the targets on the host use when the user selects `requested`.
    /// A host where ICMP is not permitted uses UDP.
    public func probeProtocol(for requested: ProbeProtocol) -> ProbeProtocol {
        requested == .icmp && icmpProblem != nil ? .udp : requested
    }

    /// Why the targets on the host cannot use ICMP, or nil when ICMP is permitted.
    /// A Windows host has its own problem text (`WindowsInfo.problem`).
    public var icmpProblem: String? {
        guard !icmpPermitted, !isWindows else { return nil }
        let who = user.map { $0.isEmpty ? "this user" : "the user “\($0)”" } ?? "this user"
        let setting = "net.ipv4.ping_group_range"
        let range = pingGroupRange.flatMap { $0.isEmpty ? nil : $0 }
        let why = range.map { "No group of the user is in \(setting) (\($0))." }
            ?? "The host does not permit ICMP sockets for the groups of the user (\(setting))."
        return "ICMP is not permitted for \(who) on this host. HopTrace uses UDP. \(why) "
            + "To use ICMP, add a group of the user to \(setting) on the host."
    }

    /// Makes the result of the detect script (`key=value` lines). Nil when `os` or `cpu` is missing.
    static func fromDetect(_ kv: [String: String]) -> RemoteInfo? {
        guard let os = kv["os"], let cpu = kv["cpu"] else { return nil }
        let tools = (kv["tools"] ?? "").split(separator: " ").map(String.init)
        func nonEmpty(_ k: String) -> String? { (kv[k]?.isEmpty ?? true) ? nil : kv[k] }
        return RemoteInfo(os: os, osVersion: kv["osVersion"] ?? "", cpu: cpu,
                          icmpPermitted: kv["icmp"] == "1", capNetRaw: kv["capNetRaw"] == "1",
                          tools: tools, hashTool: tools.first { $0 == "sha256sum" } ?? tools.first { $0 == "shasum" },
                          baseDir: nonEmpty("baseDir"), user: nonEmpty("user"),
                          pingGroupRange: nonEmpty("pingGroupRange"))
    }
}

/// What detect found on a Windows host.
public struct WindowsInfo: Sendable, Equatable {
    /// Product name, for example "Microsoft Windows 11 Pro".
    public var osName: String
    public var psVersion: String
    /// "FullLanguage" is necessary. "ConstrainedLanguage" blocks the agent.
    public var languageMode: String
    /// True when the SSH commands run in `cmd.exe` (the default of Windows OpenSSH).
    public var shellIsCmd: Bool

    /// Why the agent cannot run on this host, or nil.
    public var problem: String? {
        if !shellIsCmd {
            return "The SSH default shell of this Windows host is not cmd.exe. HopTrace supports only cmd.exe (the default of OpenSSH for Windows)."
        }
        if languageMode != "FullLanguage" {
            return "PowerShell on this host runs in \(languageMode) mode. HopTrace installs its Windows agent with PowerShell, which needs FullLanguage mode."
        }
        return nil
    }
}

public struct CleanupReport: Sendable, Equatable {
    public enum Process: String, Sendable { case none, notRunning, terminated, killed }
    public var process: Process
    public var directoryRemoved: Bool
}

public struct SweepReport: Sendable, Equatable {
    public var removed: [String]
    public var kept: Int
}

/// Runs scripts and the agent on a remote host with the system `ssh`.
/// The remote command is always `/bin/sh` (the login shell can be fish or csh).
/// A script goes on stdin. A payload never shares stdin with a script.
public struct SSHRunner: Sendable {
    public static let defaultBaseDirs = ["/tmp", "$HOME/.cache/hoptrace"]

    public static let commonOptions: [String] = [
        "-T",
        "-o", "BatchMode=yes",
        "-o", "StrictHostKeyChecking=yes",
        "-o", "ConnectTimeout=10",
        "-o", "ServerAliveInterval=10",
        "-o", "ServerAliveCountMax=3",
        // No connection sharing (v1). A shared master from ~/.ssh/config would hide host key checks.
        "-o", "ControlMaster=no",
        "-o", "ControlPath=none",
    ]

    public var sshPath: String
    /// Extra ssh options. They go before the common options (ssh uses the first value).
    public var extraOptions: [String]
    public var baseDirs: [String]

    public init(sshPath: String = "/usr/bin/ssh", extraOptions: [String] = [],
                baseDirs: [String] = SSHRunner.defaultBaseDirs) {
        self.sshPath = sshPath
        self.extraOptions = extraOptions
        self.baseDirs = baseDirs
    }

    // MARK: Command line

    public func arguments(host: String, remoteCommand: String) throws -> [String] {
        extraOptions + Self.commonOptions + ["--", try RemoteSafe.host(host), remoteCommand]
    }

    // MARK: Low level

    static func ignoreSIGPIPE() { _ = sigpipeOnce }
    private static let sigpipeOnce: Void = { signal(SIGPIPE, SIG_IGN) }()

    /// Run ssh to the end. Reads stdout and stderr at the same time as it writes stdin.
    func execute(host: String, remoteCommand: String, stdin: Data) async throws -> SSHResult {
        let args = try arguments(host: host, remoteCommand: remoteCommand)
        Self.ignoreSIGPIPE()
        let job = Job(executable: sshPath, arguments: args, stdin: stdin)
        let result: SSHResult = try await withCheckedThrowingContinuation { c in
            DispatchQueue.global().async {
                do { c.resume(returning: try job.run()) } catch { c.resume(throwing: error) }
            }
        }
        if result.status == 255 { throw SSHError.classify(host: host, stderr: result.stderr) }
        return result
    }

    private final class Job: @unchecked Sendable {
        let process = Process()
        let inP = Pipe(), outP = Pipe(), errP = Pipe()
        let stdin: Data
        private let lock = NSLock()
        private var out = Data(), err = Data()

        init(executable: String, arguments: [String], stdin: Data) {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = inP
            process.standardOutput = outP
            process.standardError = errP
            self.stdin = stdin
        }

        func run() throws -> SSHResult {
            try process.run()
            let group = DispatchGroup()
            func spawn(_ body: @escaping @Sendable () -> Void) {
                group.enter()
                DispatchQueue.global().async { body(); group.leave() }
            }
            spawn { [self] in
                let d = outP.fileHandleForReading.readDataToEndOfFile()
                lock.withLock { out = d }
            }
            spawn { [self] in
                let d = errP.fileHandleForReading.readDataToEndOfFile()
                lock.withLock { err = d }
            }
            spawn { [self] in
                try? inP.fileHandleForWriting.write(contentsOf: stdin)
                try? inP.fileHandleForWriting.close()
            }
            process.waitUntilExit()
            group.wait()
            return lock.withLock {
                SSHResult(stdout: String(decoding: out, as: UTF8.self),
                          stderr: String(decoding: err, as: UTF8.self),
                          status: process.terminationStatus)
            }
        }
    }

    // MARK: Scripts

    /// Marker line, then the script. Output before the marker is shell noise.
    public static func makeMarker() -> String { "HOPTRACE-MARKER-" + UUID().uuidString.replacingOccurrences(of: "-", with: "") }

    /// Text after the marker line, or nil if the marker is missing.
    public static func parseOutput(_ stdout: String, marker: String) -> String? {
        var lines = stdout.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        guard let i = lines.firstIndex(of: marker) else { return nil }
        lines.removeFirst(i + 1)
        return lines.joined(separator: "\n")
    }

    /// Run a script on `/bin/sh` on the host. Returns the output after the marker.
    @discardableResult
    public func runScript(host: String, script: String) async throws -> SSHResult {
        let marker = Self.makeMarker()
        let full = "printf '%s\\n' \(marker)\n" + script + "\nexit 0\n"
        var r = try await execute(host: host, remoteCommand: "/bin/sh", stdin: Data(full.utf8))
        guard let body = Self.parseOutput(r.stdout, marker: marker) else {
            throw SSHError(kind: .noMarker, message:
                "The host \(host) gave no valid answer (exit \(r.status)). \(r.stderr.prefix(200))")
        }
        r.stdout = body
        return r
    }

    /// `key=value` lines to a dictionary.
    static func keyValues(_ text: String) -> [String: String] {
        var d: [String: String] = [:]
        for line in text.components(separatedBy: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            d[String(line[..<eq])] = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        }
        return d
    }

    /// Run a script and fail on a non-zero exit. Returns the key-value lines.
    private func runChecked(host: String, script: String, what: String) async throws -> [String: String] {
        let r = try await runScript(host: host, script: script)
        let kv = Self.keyValues(r.stdout)
        guard r.status == 0, kv["error"] == nil else {
            let why = kv["error"] ?? r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SSHError(kind: kv["error"]?.hasPrefix("integrity") == true ? .integrity : .scriptFailed,
                           message: "\(what) failed on \(host): \(why)")
        }
        return kv
    }

    // MARK: Steps

    public func detect(host: String) async throws -> RemoteInfo {
        let bases = try baseDirs.map { RemoteSafe.shellBase(try RemoteSafe.baseDir($0)) }.joined(separator: " ")
        let r: SSHResult
        do {
            r = try await runScript(host: host, script: RemoteScripts.detect(bases: bases))
        } catch let e as SSHError where e.kind == .noMarker {
            // `/bin/sh` does not exist: try Windows.
            if let w = try await detectWindows(host: host) { return w }
            throw e
        }
        guard let info = RemoteInfo.fromDetect(Self.keyValues(r.stdout)) else {
            throw SSHError(kind: .scriptFailed, message: "Detect failed on \(host): \(r.stderr.prefix(200))")
        }
        return info
    }

    /// Make `<base>/hoptrace-XXXXXX` on the host. Returns its path.
    public func prepare(host: String, baseDir: String) async throws -> String {
        let base = try RemoteSafe.path(baseDir, what: "base directory")
        let kv = try await runChecked(host: host, script: RemoteScripts.prepare(base: base), what: "Prepare")
        guard let dir = kv["dir"] else { throw SSHError(kind: .scriptFailed, message: "Prepare gave no directory on \(host).") }
        guard (try? RemoteSafe.runDir(dir)) != nil, dir.hasPrefix(base + "/hoptrace-") else {
            throw SSHError(kind: .scriptFailed, message: "Prepare gave a bad directory on \(host): \(dir.prefix(60))")
        }
        return dir
    }

    /// Send the gzip payload to `<dir>/agent.gz`.
    public func upload(host: String, dir: String, gzipData: Data) async throws {
        let d = try RemoteSafe.runDir(dir)
        let r = try await execute(host: host, remoteCommand: "cat > \(d)/agent.gz", stdin: gzipData)
        guard r.status == 0 else {
            throw SSHError(kind: .other, message: "Upload to \(host) failed: \(r.stderr.prefix(200))")
        }
    }

    /// Check size, unpack, check SHA-256 (of the unpacked binary), write run.json.
    public func finalize(host: String, dir: String, size: Int, sha256: String, runID: String,
                         owner: String, ttlSeconds: Int) async throws {
        let d = try RemoteSafe.runDir(dir)
        let id = try RemoteSafe.word(runID, what: "run id")
        let own = try RemoteSafe.word(owner, what: "owner")
        let hash = try RemoteSafe.word(sha256.lowercased(), what: "SHA-256")
        guard size >= 0, ttlSeconds > 0 else { throw RemoteSafe.invalid("number", "\(size) \(ttlSeconds)") }
        _ = try await runChecked(host: host,
            script: RemoteScripts.finalize(dir: d, size: size, sha256: hash, runID: id, owner: own, ttl: ttlSeconds),
            what: "Finalize")
    }

    /// Start the agent. The returned process runs until the agent ends or you stop it.
    public func start(host: String, dir: String, runID: String, lease: Int, maxDuration: Int) throws -> AgentProcess {
        let d = try RemoteSafe.runDir(dir)
        let id = try RemoteSafe.word(runID, what: "run id")
        guard lease > 0, maxDuration > 0 else { throw RemoteSafe.invalid("number", "\(lease) \(maxDuration)") }
        let cmd = "\(d)/hoptrace-agent --stdio --run-id \(id) --run-dir \(d) --lease \(lease) --max-duration \(maxDuration)"
        return try AgentProcess(executable: sshPath, arguments: try arguments(host: host, remoteCommand: cmd))
    }

    /// Stop the agent of this run (if it still runs) and remove its directory.
    @discardableResult
    public func cleanup(host: String, dir: String, runID: String) async throws -> CleanupReport {
        let d = try RemoteSafe.runDir(dir)
        let id = try RemoteSafe.word(runID, what: "run id")
        let kv = try await runChecked(host: host, script: RemoteScripts.cleanup(dir: d, runID: id), what: "Cleanup")
        return CleanupReport(process: CleanupReport.Process(rawValue: kv["process"] ?? "") ?? .none,
                             directoryRemoved: kv["removed"] == "1")
    }

    /// Remove old run directories: run.json expired (remote clock) and no live agent.
    public func sweep(host: String, baseDirs: [String]? = nil) async throws -> SweepReport {
        let bases = try (baseDirs ?? self.baseDirs).map { RemoteSafe.shellBase(try RemoteSafe.baseDir($0)) }.joined(separator: " ")
        let r = try await runScript(host: host, script: RemoteScripts.sweep(bases: bases))
        let kv = Self.keyValues(r.stdout)
        let removed = r.stdout.components(separatedBy: "\n").compactMap { l -> String? in
            l.hasPrefix("removedDir=") ? String(l.dropFirst("removedDir=".count)) : nil
        }
        return SweepReport(removed: removed, kept: Int(kv["kept"] ?? "") ?? 0)
    }
}
#endif
