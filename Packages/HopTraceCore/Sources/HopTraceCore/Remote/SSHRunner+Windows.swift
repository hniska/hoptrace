#if os(macOS)
import Foundation

/// Steps for Windows hosts. The remote commands run in `cmd.exe`; see `WindowsAgent`.
extension SSHRunner {
    /// Detect for a Windows host. Returns nil when the host does not reply as Windows.
    public func detectWindows(host: String) async throws -> RemoteInfo? {
        let marker = Self.makeMarker()
        let r = try await execute(host: host, remoteCommand: WindowsAgent.detectCommand(marker: marker), stdin: Data())
        guard let body = Self.parseOutput(r.stdout, marker: marker) else { return nil }
        let kv = Self.keyValues(body)
        guard kv["os"] == "Windows" else { return nil }
        let lang = kv["lang"] ?? ""
        let info = WindowsInfo(osName: kv["osName"] ?? "Windows", psVersion: kv["ps"] ?? "", languageMode: lang,
                               shellIsCmd: kv["cmd"] == "Windows_NT")
        return RemoteInfo(os: "Windows", osVersion: kv["osVersion"] ?? "", cpu: WindowsAgent.cpuName(kv["cpu"] ?? ""),
                          icmpPermitted: info.problem == nil, capNetRaw: false, tools: [], hashTool: nil,
                          baseDir: nil, windows: info)
    }

    /// Run a PowerShell script through the stub. Returns the output after the marker.
    func runWindowsScript(host: String, script: (String) -> String, data: [String] = [],
                          what: String) async throws -> String {
        let marker = Self.makeMarker()
        let r = try await execute(host: host, remoteCommand: WindowsAgent.command(tag: "script"),
                                  stdin: WindowsAgent.payload(script: script(marker), data: data))
        guard let body = Self.parseOutput(r.stdout, marker: marker) else {
            let why = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)
            throw SSHError(kind: .noMarker, message: "\(what) failed on \(host) (exit \(r.status)). \(why)")
        }
        return body
    }

    /// Writes the agent to the folder of the run and checks its SHA-256.
    /// Returns the folder name (`WindowsAgent.runName`).
    public func installWindows(host: String, runID: String, expiry: Int, gzipData: Data, sha256: String) async throws -> String {
        let id = try RemoteSafe.word(runID, what: "run id")
        guard expiry > 0 else { throw RemoteSafe.invalid("number", "\(expiry)") }
        let name = WindowsAgent.runName(runID: id, expiry: expiry)
        let body = try await runWindowsScript(host: host, script: { WindowsAgent.installScript(marker: $0, runName: name) },
                                              data: WindowsAgent.uploadLines(gzipData), what: "Upload")
        let got = Self.keyValues(body)["sha"] ?? ""
        guard got == sha256.lowercased() else {
            _ = try? await cleanupWindows(host: host, runName: name, runID: id)
            throw SSHError(kind: .noMarker, message: "Upload to \(host) failed: the agent has SHA-256 \(got.isEmpty ? "(none)" : got), expected \(sha256).")
        }
        return name
    }

    /// Start the agent of a run.
    public func startWindows(host: String, runName: String, runID: String, lease: Int, maxDuration: Int) throws -> AgentProcess {
        let id = try RemoteSafe.word(runID, what: "run id")
        let name = try RemoteSafe.word(runName, what: "run folder")
        guard lease > 0, maxDuration > 0 else { throw RemoteSafe.invalid("number", "\(lease) \(maxDuration)") }
        let cmd = WindowsAgent.startCommand(runName: name, runID: id, lease: lease, maxDuration: maxDuration)
        return try AgentProcess(executable: sshPath, arguments: try arguments(host: host, remoteCommand: cmd))
    }

    /// Stop the agent of this run if it still runs, and remove the folder of the run.
    @discardableResult
    public func cleanupWindows(host: String, runName: String, runID: String) async throws -> CleanupReport {
        let id = try RemoteSafe.word(runID, what: "run id")
        let name = try RemoteSafe.word(runName, what: "run folder")
        let kv = Self.keyValues(try await runWindowsScript(
            host: host, script: { WindowsAgent.cleanupScript(marker: $0, runName: name, runID: id) }, what: "Cleanup"))
        let killed = Int(kv["killed"] ?? "") ?? 0
        return CleanupReport(process: killed > 0 ? .killed : .notRunning, directoryRemoved: kv["removed"] == "1")
    }

    /// Stop the agents and remove the folders of old runs whose expiry passed (clock of the host).
    public func sweepWindows(host: String) async throws -> SweepReport {
        let body = try await runWindowsScript(host: host, script: { WindowsAgent.sweepScript(marker: $0) }, what: "Sweep")
        let removed = body.components(separatedBy: "\n").compactMap { l -> String? in
            l.hasPrefix("removedDir=") ? String(l.dropFirst("removedDir=".count)) : nil
        }
        return SweepReport(removed: removed, kept: Int(Self.keyValues(body)["kept"] ?? "") ?? 0)
    }
}
#endif
