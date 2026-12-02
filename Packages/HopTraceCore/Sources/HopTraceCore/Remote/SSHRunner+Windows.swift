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
    func runWindowsScript(host: String, script: (String) -> String, what: String) async throws -> [String: String] {
        let marker = Self.makeMarker()
        let r = try await execute(host: host, remoteCommand: WindowsAgent.command(tag: "script"),
                                  stdin: WindowsAgent.payload(script: script(marker)))
        guard let body = Self.parseOutput(r.stdout, marker: marker) else {
            let why = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
            throw SSHError(kind: .noMarker, message: "\(what) failed on \(host) (exit \(r.status)). \(why)")
        }
        return Self.keyValues(body)
    }

    /// Start the PowerShell agent. The returned process has the script on its stdin already.
    /// `expiry` (Unix seconds) goes into the command line for the sweep of a later run.
    public func startWindows(host: String, runID: String, lease: Int, maxDuration: Int, expiry: Int) throws -> AgentProcess {
        let id = try RemoteSafe.word(runID, what: "run id")
        guard lease > 0, maxDuration > 0, expiry > 0 else { throw RemoteSafe.invalid("number", "\(lease) \(maxDuration)") }
        let cmd = WindowsAgent.command(tag: WindowsAgent.agentTag(runID: id, expiry: expiry))
        let agent = try AgentProcess(executable: sshPath, arguments: try arguments(host: host, remoteCommand: cmd))
        try agent.write(WindowsAgent.payload(script: WindowsAgent.agentScript(runID: id, lease: lease, maxDuration: maxDuration)))
        return agent
    }

    /// Stop the agent of this run if it still runs. There is no directory to remove.
    @discardableResult
    public func cleanupWindows(host: String, runID: String) async throws -> CleanupReport {
        let id = try RemoteSafe.word(runID, what: "run id")
        let kv = try await runWindowsScript(host: host, script: { WindowsAgent.cleanupScript(marker: $0, runID: id) },
                                            what: "Cleanup")
        let killed = Int(kv["killed"] ?? "") ?? 0
        return CleanupReport(process: killed > 0 ? .killed : .notRunning, directoryRemoved: true)
    }

    /// Stop old agents whose expiry time passed (clock of the host).
    public func sweepWindows(host: String) async throws -> SweepReport {
        let marker = Self.makeMarker()
        let r = try await execute(host: host, remoteCommand: WindowsAgent.command(tag: "script"),
                                  stdin: WindowsAgent.payload(script: WindowsAgent.sweepScript(marker: marker)))
        guard let body = Self.parseOutput(r.stdout, marker: marker) else {
            throw SSHError(kind: .noMarker, message: "Sweep failed on \(host) (exit \(r.status)).")
        }
        let removed = body.components(separatedBy: "\n").compactMap { l -> String? in
            l.hasPrefix("removedDir=") ? String(l.dropFirst("removedDir=".count)) : nil
        }
        return SweepReport(removed: removed, kept: Int(Self.keyValues(body)["kept"] ?? "") ?? 0)
    }
}
#endif
