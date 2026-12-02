#if os(macOS)
import CryptoKit
import Foundation
import Testing
@testable import HopTraceCore

/// Fake ssh: takes the ssh options, `--`, a host, then runs the remote command on this Mac.
/// Special host names simulate ssh errors.
final class SSHFixture: @unchecked Sendable {
    let root: URL
    let fakeSSH: String
    let base: String
    let argsFile: URL

    static let fakeScript = #"""
    #!/bin/sh
    printf '%s\n' "$@" > "$(dirname "$0")/last-args"
    while [ $# -gt 0 ]; do
      case "$1" in
        -o|-p|-i|-l) shift 2;;
        --) shift; break;;
        -*) shift;;
        *) break;;
      esac
    done
    host=$1; shift
    case "$host" in
      unknown-key.test)
        echo "No ED25519 host key is known for unknown-key.test and you have requested strict checking." >&2
        echo "Host key verification failed." >&2; exit 255;;
      changed-key.test)
        echo "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@" >&2
        echo "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @" >&2
        echo "Host key verification failed." >&2; exit 255;;
      denied.test) echo "user@denied.test: Permission denied (publickey)." >&2; exit 255;;
      refused.test) echo "ssh: connect to host refused.test port 22: Connection refused" >&2; exit 255;;
      dns.test) echo "ssh: Could not resolve hostname dns.test: nodename nor servname provided, or not known" >&2; exit 255;;
      noisy.test) echo "Welcome to the fake host"; echo "last login: never";;
      windows*.test)
        case "$*" in
          powershell*|"cd /d "*) exec python3 "$(dirname "$0")/fake-windows.py" "$host" "$*";;
          *) cat > /dev/null; echo "'$1' is not recognized as an internal or external command," >&2; exit 1;;
        esac;;
    esac
    exec /bin/sh -c "$*"
    """#

    /// A fake agent. It writes its pid, removes itself, prints the magic, then reads stdin.
    /// `exec` keeps the pid. The command line still holds the run id.
    static func agentScript(ignoreTerm: Bool = false) -> String {
        """
        #!/bin/sh
        dir=""; prev=""
        for a in "$@"; do [ "$prev" = --run-dir ] && dir=$a; prev=$a; done
        echo $$ > "$dir/agent.pid"
        rm -f "$0"
        \(ignoreTerm ? "trap '' TERM" : "")
        printf HOPTRC01
        exec /bin/sh -c 'while read l; do :; done' fake "$@"
        """
    }

    init() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("ssht\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        fakeSSH = root.appendingPathComponent("fake-ssh").path
        try Self.fakeScript.write(toFile: fakeSSH, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSSH)
        base = root.appendingPathComponent("base").path
        try fm.createDirectory(atPath: base, withIntermediateDirectories: true)
        argsFile = root.appendingPathComponent("last-args")
        try Self.fakeWindows.write(to: root.appendingPathComponent("fake-windows.py"), atomically: true, encoding: .utf8)
    }

    /// Fake Windows host. Commands:
    /// - `powershell` with the detect command: prints the detect values.
    /// - `powershell` with the stub and a script on stdin: install (base64 gzip lines until
    ///   `END`, written to `winruns/<run>/hoptrace-agent`), cleanup or sweep.
    /// - `cd /d "%LOCALAPPDATA%\HopTrace\runs\<run>" && .\hoptrace-agent.exe <args>`: runs
    ///   the installed program with the arguments (the tests install the simulated Go agent).
    /// Host `windows-clm.test` reports Constrained Language Mode. Each command line is
    /// added to `windows-commands`.
    static let fakeWindows = #"""
    import base64, gzip, hashlib, os, re, shutil, signal, subprocess, sys, time
    host, cmd = sys.argv[1], sys.argv[2]
    root = os.path.dirname(os.path.abspath(__file__))
    runs = os.path.join(root, "winruns")
    with open(os.path.join(root, "windows-commands"), "a") as f: f.write(cmd + "\n")
    m = re.search(r"Write-Output (HOPTRACE-MARKER-[0-9A-Fa-f]+) os=Windows cmd=%OS%", cmd)
    if m:
        print("noise before the marker")
        lang = "ConstrainedLanguage" if host == "windows-clm.test" else "FullLanguage"
        print("\n".join([m.group(1), "os=Windows", "cmd=Windows_NT", "lang=" + lang, "ps=5.1.26100.1",
                         "cpu=AMD64", "osVersion=10.0.26200", "osName=Microsoft Windows 11 Pro"]))
        sys.exit(0)
    m = re.match(r'cd /d "%LOCALAPPDATA%\\HopTrace\\runs\\([A-Za-z0-9-]+)" && \.\\hoptrace-agent\.exe (.*)$', cmd)
    if m:
        d = os.path.join(runs, m.group(1)); os.chdir(d)
        exe = os.path.join(d, "hoptrace-agent")
        os.execv(exe, [exe] + m.group(2).split(" "))
    def agents(run_id):
        out = subprocess.run(["pgrep", "-f", "hoptrace-agent --stdio --run-id %s " % run_id], capture_output=True, text=True)
        return [int(p) for p in out.stdout.split()]
    def stop_agent(run_id):
        pids = agents(run_id)
        for p in pids:
            try: os.kill(p, signal.SIGKILL)
            except ProcessLookupError: pass
        for _ in range(50):
            if not agents(run_id): break
            time.sleep(0.1)
        return len(pids)
    n = int(sys.stdin.readline())
    script = "".join(sys.stdin.readline() for _ in range(n))
    marker = re.search(r"HOPTRACE-MARKER-[0-9A-Fa-f]+", script).group(0)
    if "Get-FileHash" in script:
        name = re.search(r"HopTrace\\runs\\([A-Za-z0-9-]+)", script).group(1)
        lines = []
        for line in sys.stdin:
            line = line.strip()
            if line == "END": break
            lines.append(line)
        data = gzip.decompress(base64.b64decode("".join(lines)))
        d = os.path.join(runs, name); os.makedirs(d, exist_ok=True)
        exe = os.path.join(d, "hoptrace-agent")
        with open(exe, "wb") as f: f.write(data)
        os.chmod(exe, 0o755)
        print(marker); print("sha=" + hashlib.sha256(data).hexdigest()); print("size=%d" % len(data))
    elif "killed=" in script:
        run_id = re.search(r"Stop-Agent '(r[0-9a-f]+)'", script).group(1)
        name = re.search(r"HopTrace\\runs\\([A-Za-z0-9-]+)", script).group(1)
        killed = stop_agent(run_id)
        shutil.rmtree(os.path.join(runs, name), ignore_errors=True)
        print(marker); print("killed=%d" % killed); print("removed=%d" % (0 if os.path.exists(os.path.join(runs, name)) else 1))
    else:
        print(marker)
        kept = 0
        for name in sorted(os.listdir(runs)) if os.path.isdir(runs) else []:
            mm = re.match(r"^(r[0-9a-f]+)-([0-9]+)$", name)
            started = os.path.exists(os.path.join(runs, name, "agent.pid"))
            if mm and (int(mm.group(2)) < time.time() or (started and not agents(mm.group(1)))):
                stop_agent(mm.group(1))
                shutil.rmtree(os.path.join(runs, name), ignore_errors=True)
                print("removedDir=" + name)
            else: kept += 1
        print("kept=%d" % kept)
    """#

    deinit { try? FileManager.default.removeItem(at: root) }

    func runner(bases: [String]? = nil) -> SSHRunner {
        SSHRunner(sshPath: fakeSSH, extraOptions: [], baseDirs: bases ?? [base])
    }

    var lastArgs: [String] {
        ((try? String(contentsOf: argsFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    static func gzip(_ text: String) throws -> Data { try gzip(data: Data(text.utf8)) }

    static func gzip(data: Data) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        p.arguments = ["-c"]
        let i = Pipe(), o = Pipe()
        p.standardInput = i; p.standardOutput = o
        try p.run()
        // Write on a thread: a large input fills the pipe before gzip writes its output.
        let input = i.fileHandleForWriting
        let writer = Thread {
            try? input.write(contentsOf: data)
            try? input.close()
        }
        writer.start()
        let d = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return d
    }

    static func sha(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Run the full flow up to the start step. Returns the run directory.
    func install(_ r: SSHRunner, host: String = "ok.test", runID: String, script: String? = nil) async throws -> String {
        let script = script ?? Self.agentScript()
        let info = try await r.detect(host: host)
        let dir = try await r.prepare(host: host, baseDir: try #require(info.baseDir))
        let gz = try Self.gzip(script)
        try await r.upload(host: host, dir: dir, gzipData: gz)
        try await r.finalize(host: host, dir: dir, size: gz.count, sha256: Self.sha(script),
                             runID: runID, owner: "hoptrace-test", ttlSeconds: 3600)
        return dir
    }
}

func pidAlive(_ pid: Int32) -> Bool {
    // A zombie counts as dead. ps shows state Z.
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-o", "stat=", "-p", "\(pid)"]
    let o = Pipe()
    p.standardOutput = o
    try? p.run()
    let out = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    let s = out.trimmingCharacters(in: .whitespacesAndNewlines)
    return !s.isEmpty && !s.hasPrefix("Z")
}

@Suite struct SSHRunnerTests {
    // MARK: Validation and options

    @Test func hostValidation() throws {
        for ok in ["servern", "user@host.example", "192.168.1.1", "fe80::1"] { _ = try RemoteSafe.host(ok) }
        for bad in ["", "-oProxyCommand=x", "a b", "a\tb", "a\nb", "host\u{7f}", "a\u{0}b"] {
            #expect(throws: SSHError.self) { try RemoteSafe.host(bad) }
        }
    }

    @Test func optionsAndDoubleDash() throws {
        let r = SSHRunner(extraOptions: ["-o", "UserKnownHostsFile=/dev/null"])
        let a = try r.arguments(host: "h", remoteCommand: "/bin/sh")
        #expect(a.suffix(3) == ["--", "h", "/bin/sh"])
        #expect(a.first == "-o")
        for o in ["BatchMode=yes", "StrictHostKeyChecking=yes", "ConnectTimeout=10",
                  "ServerAliveInterval=10", "ServerAliveCountMax=3", "ControlMaster=no", "ControlPath=none"] { #expect(a.contains(o)) }
        #expect(a.contains("-T"))
        #expect(throws: SSHError.self) { try r.arguments(host: "-x", remoteCommand: "/bin/sh") }
    }

    @Test func charsetRejectsBadValues() throws {
        for bad in ["/tmp/a b", "/tmp/a;rm", "/tmp/$x", "/tmp/a'b", "/tmp/../etc", "tmp/x", "/tmp//x", "/tmp/a\nb", "/tmp/`x`", ""] {
            #expect(throws: SSHError.self) { try RemoteSafe.path(bad) }
        }
        for bad in ["a b", "a;b", "a/b", "", "$(x)", "a\"b"] {
            #expect(throws: SSHError.self) { try RemoteSafe.word(bad) }
        }
        #expect(throws: SSHError.self) { try RemoteSafe.runDir("/tmp/other") }
        #expect(throws: SSHError.self) { try RemoteSafe.runDir("/tmp/hoptrace-") }
        _ = try RemoteSafe.runDir("/tmp/hoptrace-aB3dE9")
        _ = try RemoteSafe.baseDir("$HOME/.cache/hoptrace")
        #expect(throws: SSHError.self) { try RemoteSafe.baseDir("$HOME/../x") }
        #expect(throws: SSHError.self) { try RemoteSafe.baseDir("$(id)") }
    }

    @Test func runnerRejectsBadArguments() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        await #expect(throws: SSHError.self) { try await r.prepare(host: "ok.test", baseDir: "/tmp/a b") }
        await #expect(throws: SSHError.self) { try await r.upload(host: "ok.test", dir: "/tmp/x", gzipData: Data()) }
        await #expect(throws: SSHError.self) { try await r.cleanup(host: "ok.test", dir: "/tmp/hoptrace-abc", runID: "a;b") }
        #expect(throws: SSHError.self) { try r.start(host: "ok.test", dir: "/tmp/hoptrace-abc", runID: "a b", lease: 1, maxDuration: 1) }
        await #expect(throws: SSHError.self) { try await r.runScript(host: "-bad", script: "true") }
    }

    // MARK: Marker

    @Test func markerParsingIgnoresNoise() {
        let out = "Welcome\nMOTD\nMARK\r\nos=Linux\nx=1\n"
        #expect(SSHRunner.parseOutput(out, marker: "MARK") == "os=Linux\nx=1\n")
        #expect(SSHRunner.parseOutput("nothing here", marker: "MARK") == nil)
        #expect(SSHRunner.makeMarker() != SSHRunner.makeMarker())
    }

    @Test func runScriptSkipsShellNoise() async throws {
        let f = try SSHFixture()
        let r = try await f.runner().runScript(host: "noisy.test", script: "echo hello")
        #expect(r.stdout == "hello\n")
        #expect(r.status == 0)
        #expect(f.lastArgs.contains("--"))
        #expect(f.lastArgs.last == "/bin/sh")
    }

    // MARK: Errors

    @Test func errorClassification() {
        func k(_ s: String) -> SSHError { SSHError.classify(host: "h", stderr: s) }
        let unknown = k("No ED25519 host key is known for h and you have requested strict checking.\nHost key verification failed.")
        #expect(unknown.kind == .unknownHostKey)
        #expect(unknown.isPermanent)
        #expect(unknown.message.contains("ssh h"))
        let changed = k("@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\nHost key verification failed.")
        #expect(changed.kind == .changedHostKey && changed.isPermanent)
        let auth = k("u@h: Permission denied (publickey,password).")
        #expect(auth.kind == .authenticationFailed && auth.isPermanent)
        for s in ["ssh: connect to host h port 22: Connection refused",
                  "ssh: connect to host h port 22: Operation timed out",
                  "ssh: connect to host h port 22: Connection timed out",
                  "ssh: connect to host h port 22: No route to host",
                  "ssh: connect to host h port 22: Network is unreachable"] {
            let e = k(s)
            #expect(e.kind == .connectionFailed, "\(s)")
            #expect(!e.isPermanent)
        }
        for s in ["ssh: Could not resolve hostname h: nodename nor servname provided, or not known",
                  "ssh: Could not resolve hostname h: Name or service not known"] {
            #expect(k(s).kind == .dnsFailure)
            #expect(!k(s).isPermanent)
        }
        #expect(k("something odd").kind == .other)
    }

    @Test func fakeHostsGiveClassifiedErrors() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        for (host, kind) in [("unknown-key.test", SSHError.Kind.unknownHostKey), ("changed-key.test", .changedHostKey),
                             ("denied.test", .authenticationFailed), ("refused.test", .connectionFailed),
                             ("dns.test", .dnsFailure)] {
            do {
                _ = try await r.detect(host: host)
                Issue.record("no error for \(host)")
            } catch let e as SSHError { #expect(e.kind == kind, "\(host)") }
        }
    }

    // MARK: Detect

    @Test func detectOnThisMac() async throws {
        let f = try SSHFixture()
        let info = try await f.runner().detect(host: "ok.test")
        #expect(info.os == "Darwin")
        #expect(info.cpu == "arm64" || info.cpu == "x86_64")
        #expect(info.icmpPermitted)
        #expect(!info.capNetRaw)
        for t in ["gunzip", "head", "mktemp", "shasum"] { #expect(info.tools.contains(t)) }
        #expect(info.hashTool != nil)
        #expect(info.baseDir == f.base)
        #expect(!info.osVersion.isEmpty)
    }

    @Test func detectSkipsBaseDirThatCannotBeWritten() async throws {
        let f = try SSHFixture()
        let ro = f.root.appendingPathComponent("ro").path
        try FileManager.default.createDirectory(atPath: ro, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o500])
        let info = try await f.runner(bases: [ro, f.base]).detect(host: "ok.test")
        #expect(info.baseDir == f.base)
        let none = try await f.runner(bases: [ro]).detect(host: "ok.test")
        #expect(none.baseDir == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ro)
    }

    // MARK: Flow

    @Test func fullFlow() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        let id = "run\(UUID().uuidString.prefix(8))"
        let dir = try await f.install(r, runID: id)
        #expect(dir.hasPrefix(f.base + "/hoptrace-"))
        let json = try String(contentsOfFile: dir + "/run.json", encoding: .utf8)
        #expect(json.contains("\"runID\":\"\(id)\""))
        #expect(json.contains("\"owner\":\"hoptrace-test\""))
        let exp = try #require(Int(json.split(separator: ":").last!.dropLast(2)))
        #expect(abs(exp - Int(Date().timeIntervalSince1970) - 3600) < 30)
        #expect(!FileManager.default.fileExists(atPath: dir + "/agent.gz"))

        let agent = try r.start(host: "ok.test", dir: dir, runID: id, lease: 60, maxDuration: 600)
        var got = Data()
        for await chunk in agent.stdout {
            got.append(chunk)
            if got.count >= 8 { break }
        }
        #expect(String(decoding: got.prefix(8), as: UTF8.self) == "HOPTRC01")
        let pidText = try String(contentsOfFile: dir + "/agent.pid", encoding: .utf8)
        #expect(pidText.hasSuffix("\n"))
        let pid = try #require(Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(pidAlive(pid))
        #expect(!FileManager.default.fileExists(atPath: dir + "/hoptrace-agent"))

        let report = try await r.cleanup(host: "ok.test", dir: dir, runID: id)
        #expect(report.process == .terminated)
        #expect(report.directoryRemoved)
        #expect(!FileManager.default.fileExists(atPath: dir))
        #expect(!pidAlive(pid))
        agent.closeStdin()
        agent.terminate()
        _ = await agent.waitForExit()
    }

    @Test func agentProcessStreamsAndExit() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        // The command is the real start path; use a dir with a script that echoes stdin and fails on stderr.
        let id = "run\(UUID().uuidString.prefix(8))"
        let script = """
        #!/bin/sh
        dir=""; prev=""
        for a in "$@"; do [ "$prev" = --run-dir ] && dir=$a; prev=$a; done
        echo $$ > "$dir/agent.pid"
        printf HOPTRC01
        echo "line one" >&2
        printf "partial" >&2
        head -c 3000000 /dev/zero | tr '\\0' 'x'
        cat
        exit 7
        """
        let dir = try await f.install(r, runID: id, script: script)
        let agent = try r.start(host: "ok.test", dir: dir, runID: id, lease: 60, maxDuration: 600)
        try agent.write(Data("ping".utf8))
        agent.closeStdin()
        var errs: [String] = []
        async let errTask: Void = { for await l in agent.stderrLines { errs.append(l) } }()
        var total = 0
        var tail = Data()
        for await c in agent.stdout { total += c.count; tail = (tail + c).suffix(4) }
        await errTask
        #expect(total == 8 + 3_000_000 + 4)
        #expect(String(decoding: tail, as: UTF8.self) == "ping")
        #expect(errs == ["line one", "partial"])
        #expect(await agent.waitForExit() == 7)
        #expect(await agent.waitForExit() == 7)
        try await r.cleanup(host: "ok.test", dir: dir, runID: id)
    }

    @Test func finalizeRejectsWrongSizeAndHash() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        let script = SSHFixture.agentScript()
        let gz = try SSHFixture.gzip(script)
        let dir = try await r.prepare(host: "ok.test", baseDir: f.base)
        try await r.upload(host: "ok.test", dir: dir, gzipData: gz)
        do {
            try await r.finalize(host: "ok.test", dir: dir, size: gz.count + 1, sha256: SSHFixture.sha(script),
                                 runID: "r1", owner: "o", ttlSeconds: 60)
            Issue.record("size not checked")
        } catch let e as SSHError { #expect(e.kind == .integrity) }
        do {
            try await r.finalize(host: "ok.test", dir: dir, size: gz.count, sha256: String(repeating: "0", count: 64),
                                 runID: "r1", owner: "o", ttlSeconds: 60)
            Issue.record("hash not checked")
        } catch let e as SSHError { #expect(e.kind == .integrity) }
        #expect(!FileManager.default.fileExists(atPath: dir + "/hoptrace-agent"))
        #expect(!FileManager.default.fileExists(atPath: dir + "/run.json"))
        try await r.cleanup(host: "ok.test", dir: dir, runID: "r1")
        #expect(!FileManager.default.fileExists(atPath: dir))
    }

    @Test func uploadKeepsBinaryPayload() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        let dir = try await r.prepare(host: "ok.test", baseDir: f.base)
        var payload = Data((0..<256).map { UInt8($0) })
        payload += Data(repeating: 0x0a, count: 5)
        payload += Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try await r.upload(host: "ok.test", dir: dir, gzipData: payload)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dir + "/agent.gz")) == payload)
        try await r.cleanup(host: "ok.test", dir: dir, runID: "none")
    }

    @Test func cleanupKillsStubbornAgent() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        let id = "run\(UUID().uuidString.prefix(8))"
        let dir = try await f.install(r, runID: id, script: SSHFixture.agentScript(ignoreTerm: true))
        let agent = try r.start(host: "ok.test", dir: dir, runID: id, lease: 60, maxDuration: 600)
        for await c in agent.stdout where !c.isEmpty { break }
        let pid = try #require(Int32(try String(contentsOfFile: dir + "/agent.pid", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        let report = try await r.cleanup(host: "ok.test", dir: dir, runID: id)
        #expect(report.process == .killed)
        #expect(!pidAlive(pid))
        #expect(!FileManager.default.fileExists(atPath: dir))
        agent.terminate()
    }

    /// The agent can be slow to start (hash of a 12 MB binary on a Raspberry Pi 3). A cleanup
    /// before it wrote agent.pid must still stop it: it finds the process by the run id.
    @Test func cleanupKillsAgentThatHasNoPidFileYet() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        let id = "run\(UUID().uuidString.prefix(8))"
        let slow = "#!/bin/sh\nsleep 5\n" + SSHFixture.agentScript().dropFirst("#!/bin/sh\n".count)
        let dir = try await f.install(r, runID: id, script: slow)
        let agent = try r.start(host: "ok.test", dir: dir, runID: id, lease: 60, maxDuration: 600)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!FileManager.default.fileExists(atPath: dir + "/agent.pid"))
        let report = try await r.cleanup(host: "ok.test", dir: dir, runID: id)
        #expect(report.process == .terminated || report.process == .killed, "\(report)")
        #expect(report.directoryRemoved)
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "command="]
        let out = Pipe()
        ps.standardOutput = out
        try ps.run()
        let list = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        #expect(!list.contains("--run-id \(id)"), "a process with the run id is still alive")
        agent.terminate()
    }

    @Test func cleanupDoesNotKillReusedPid() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        let dir = try await r.prepare(host: "ok.test", baseDir: f.base)
        // A live process whose command line does not hold the run id.
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer { sleeper.terminate() }
        try "\(sleeper.processIdentifier)\n".write(toFile: dir + "/agent.pid", atomically: true, encoding: .utf8)
        let report = try await r.cleanup(host: "ok.test", dir: dir, runID: "someotherrun")
        #expect(report.process == .notRunning)
        #expect(sleeper.isRunning)
        #expect(report.directoryRemoved)
    }

    @Test func cleanupRefusesOtherDirectories() async throws {
        let f = try SSHFixture()
        let other = f.base + "/keepme"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        await #expect(throws: SSHError.self) { try await f.runner().cleanup(host: "ok.test", dir: other, runID: "x") }
        #expect(FileManager.default.fileExists(atPath: other))
    }

    // MARK: Sweep

    @Test func sweepRemovesOnlyExpiredDeadDirs() async throws {
        let f = try SSHFixture()
        let r = f.runner()
        let fm = FileManager.default
        let now = Int(Date().timeIntervalSince1970)
        func make(_ name: String, expires: Int?, pid: String? = nil) throws -> String {
            let d = f.base + "/" + name
            try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
            if let e = expires {
                try "{\"runID\":\"x\",\"owner\":\"o\",\"expires\":\(e)}\n".write(toFile: d + "/run.json", atomically: true, encoding: .utf8)
            }
            if let pid { try pid.write(toFile: d + "/agent.pid", atomically: true, encoding: .utf8) }
            return d
        }
        let expiredDead = try make("hoptrace-expd01", expires: now - 100, pid: "999999\n")
        let expiredNoPid = try make("hoptrace-expd02", expires: now - 100)
        let fresh = try make("hoptrace-fresh1", expires: now + 1000)
        // Not expired, but the agent started (pid file) and is dead: a broken run.
        let freshDead = try make("hoptrace-frdead", expires: now + 1000, pid: "999999\n")
        let noJSON = try make("hoptrace-nojson", expires: nil)
        let other = try make("other-dir", expires: now - 100)
        // Expired but live: a process whose command line holds the dir path.
        let live = try make("hoptrace-live01", expires: now - 100)
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sh")
        sleeper.arguments = ["-c", "sleep 30; :", "x", live + "/hoptrace-agent"]
        try sleeper.run()
        defer { sleeper.terminate() }
        try "\(sleeper.processIdentifier)\n".write(toFile: live + "/agent.pid", atomically: true, encoding: .utf8)

        let report = try await r.sweep(host: "ok.test", baseDirs: [f.base])
        #expect(Set(report.removed) == [expiredDead, expiredNoPid, freshDead])
        #expect(report.kept == 3)
        for d in [expiredDead, expiredNoPid] { #expect(!fm.fileExists(atPath: d)) }
        for d in [fresh, noJSON, other, live] { #expect(fm.fileExists(atPath: d)) }
        #expect(sleeper.isRunning)
    }
}

/// Real hosts. Set `HOPTRACE_SSH_HOSTS=host1,host2` to run. Needs a working ssh key and known host keys.
/// Set `HOPTRACE_SSH_NOEXEC_DIR` to a noexec directory on the first host to test that skip.
@Suite struct SSHRealHostTests {
    static var hosts: [String] {
        (ProcessInfo.processInfo.environment["HOPTRACE_SSH_HOSTS"] ?? "").split(separator: ",").map(String.init)
    }

    @Test(.enabled(if: !hosts.isEmpty)) func realFlow() async throws {
        for host in Self.hosts {
            let r = SSHRunner()
            let info = try await r.detect(host: host)
            print("REAL \(host): \(info)")
            // Independent check of the ICMP permission (awk reads the sysctl file in one block).
            let check = try await r.runScript(host: host, script: """
                if [ "$(uname -s)" != Linux ]; then echo 1; exit 0; fi
                awk -v g="$(id -g)" '{ print (g >= $1 && g <= $2) ? 1 : 0 }' /proc/sys/net/ipv4/ping_group_range
                """)
            #expect(info.icmpPermitted == (check.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1"), "\(host)")
            let f = try SSHFixture()
            let script = SSHFixture.agentScript()
            let id = "run\(UUID().uuidString.prefix(8))"
            let dir = try await r.prepare(host: host, baseDir: try #require(info.baseDir))
            let gz = try SSHFixture.gzip(script)
            try await r.upload(host: host, dir: dir, gzipData: gz)
            try await r.finalize(host: host, dir: dir, size: gz.count, sha256: SSHFixture.sha(script),
                                 runID: id, owner: "hoptrace-test", ttlSeconds: 600)
            let agent = try r.start(host: host, dir: dir, runID: id, lease: 30, maxDuration: 120)
            var got = Data()
            for await c in agent.stdout { got.append(c); if got.count >= 8 { break } }
            #expect(String(decoding: got.prefix(8), as: UTF8.self) == "HOPTRC01", "\(host)")
            let report = try await r.cleanup(host: host, dir: dir, runID: id)
            print("REAL \(host): cleanup \(report)")
            #expect(report.process == .terminated)
            #expect(report.directoryRemoved)
            agent.closeStdin()
            agent.terminate()
            _ = await agent.waitForExit()
            let sw = try await r.sweep(host: host)
            print("REAL \(host): sweep \(sw)")

            // A slow agent: cleanup before agent.pid exists must find it by the run id (/proc on Linux).
            let slowID = "run\(UUID().uuidString.prefix(8))"
            let slow = "#!/bin/sh\nsleep 20\n" + SSHFixture.agentScript().dropFirst("#!/bin/sh\n".count)
            let slowDir = try await r.prepare(host: host, baseDir: try #require(info.baseDir))
            let slowGz = try SSHFixture.gzip(slow)
            try await r.upload(host: host, dir: slowDir, gzipData: slowGz)
            try await r.finalize(host: host, dir: slowDir, size: slowGz.count, sha256: SSHFixture.sha(slow),
                                 runID: slowID, owner: "hoptrace-test", ttlSeconds: 600)
            let slowAgent = try r.start(host: host, dir: slowDir, runID: slowID, lease: 30, maxDuration: 120)
            try await Task.sleep(for: .seconds(2))
            let slowReport = try await r.cleanup(host: host, dir: slowDir, runID: slowID)
            print("REAL \(host): cleanup of a slow agent \(slowReport)")
            #expect(slowReport.process == .terminated || slowReport.process == .killed, "\(host)")
            let left = try await r.runScript(host: host, script: "ps -eo args 2>/dev/null | grep -c \"[-]-run-id \(slowID) \"")
            #expect(left.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "0", "\(host): \(left.stdout)")
            slowAgent.terminate()
            _ = f
        }
    }

    @Test(.enabled(if: !hosts.isEmpty)) func realUnknownHostKey() async throws {
        let r = SSHRunner(extraOptions: ["-o", "UserKnownHostsFile=/dev/null"])
        do {
            _ = try await r.detect(host: Self.hosts[0])
            Issue.record("no error")
        } catch let e as SSHError {
            print("REAL unknown key: \(e)")
            #expect(e.kind == .unknownHostKey)
        }
    }

    @Test(.enabled(if: !hosts.isEmpty && ProcessInfo.processInfo.environment["HOPTRACE_SSH_NOEXEC_DIR"] != nil))
    func realNoExecSkipped() async throws {
        let noexec = ProcessInfo.processInfo.environment["HOPTRACE_SSH_NOEXEC_DIR"]!
        let r = SSHRunner(baseDirs: [noexec, "/tmp"])
        let info = try await r.detect(host: Self.hosts[0])
        #expect(info.baseDir == "/tmp")
    }
}
#endif
