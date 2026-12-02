#if os(macOS)
import Foundation

/// Remote commands for Windows hosts. The agent is a compiled program (`agent-windows`,
/// written in Go) that speaks `AgentWire`, as the Linux agent does. It runs the rounds and
/// sends `rawRound` frames; the app makes the records (`RoundBuilder`).
///
/// The SSH commands run in `cmd.exe` (the default shell of Windows OpenSSH).
///
/// - Install: `powershell … -Command <stub>`. The stub has no quotes and no `cmd.exe` special
///   characters. It reads one line with a line count N from stdin, then N lines of script,
///   and runs the script. The install script then reads the agent (gzip, base64 lines) from
///   the same stdin and writes it to `%LOCALAPPDATA%\HopTrace\runs\<run id>-<expiry>\`.
/// - Start: `cd /d "%LOCALAPPDATA%\…" && hoptrace-agent.exe --stdio …`. `cmd.exe` expands
///   `%LOCALAPPDATA%`, so the user name (which can have spaces and non-ASCII letters) does not
///   go through SSH.
/// - Cleanup and sweep: PowerShell scripts through the stub. They find the agent by
///   `--run-id <id>` in its command line.
///
/// Windows does not stop the process when the SSH connection closes. The agent stops by
/// itself: end of stdin, no heartbeat for `lease` seconds, or the deadline.
public enum WindowsAgent {
    /// Folder of the runs, below `%LOCALAPPDATA%`.
    static let runsFolder = #"HopTrace\runs"#
    static let exeName = "hoptrace-agent.exe"
    /// Characters in one base64 line of the upload.
    static let base64LineLength = 4096

    /// The stub for `powershell -Command`. `tag` goes into the command line.
    static func stub(tag: String) -> String {
        "$h=Write-Output hoptrace-\(tag);$e=$input;[void]$e.MoveNext();$n=[int]$e.Current;"
            + "$s=New-Object Text.StringBuilder;for($i=0;$i -lt $n;$i++){[void]$e.MoveNext();"
            + "[void]$s.AppendLine([string]$e.Current)};[scriptblock]::Create($s.ToString()).Invoke($e)"
    }

    /// Remote command that runs a script from stdin (`payload(script:)`).
    static func command(tag: String) -> String {
        "powershell -NoLogo -NoProfile -NonInteractive -Command " + stub(tag: tag)
    }

    /// Name of the folder of a run: `<run id>-<expiry, Unix seconds>`.
    static func runName(runID: String, expiry: Int) -> String { "\(runID)-\(expiry)" }

    /// Stdin for the stub: the line count, the script lines, then the data lines.
    static func payload(script: String, data: [String] = []) -> Data {
        let lines = script.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return Data((["\(lines.count)"] + lines + data).joined(separator: "\n").utf8 + [0x0a])
    }

    /// Data lines of the upload: base64 in lines, then `END`.
    static func uploadLines(_ data: Data) -> [String] {
        let b64 = data.base64EncodedString()
        var out: [String] = []
        out.reserveCapacity(b64.count / base64LineLength + 2)
        var i = b64.startIndex
        while i < b64.endIndex {
            let j = b64.index(i, offsetBy: base64LineLength, limitedBy: b64.endIndex) ?? b64.endIndex
            out.append(String(b64[i..<j]))
            i = j
        }
        return out + ["END"]
    }

    /// A PowerShell string literal in single quotes.
    static func literal(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }

    /// Remote command for detect. It needs no stdin, so it works also when the stub
    /// cannot run (Constrained Language Mode). `%OS%` expands only in `cmd.exe`.
    static func detectCommand(marker: String) -> String {
        "powershell -NoLogo -NoProfile -NonInteractive -Command Write-Output \(marker) os=Windows cmd=%OS%"
            + " ('lang='+$ExecutionContext.SessionState.LanguageMode) ('ps='+$PSVersionTable.PSVersion)"
            + " ('cpu='+$env:PROCESSOR_ARCHITECTURE) ('osVersion='+(Get-CimInstance Win32_OperatingSystem).Version)"
            + " ('osName='+(Get-CimInstance Win32_OperatingSystem).Caption)"
    }

    /// `uname -m` names for `PROCESSOR_ARCHITECTURE`.
    static func cpuName(_ arch: String) -> String {
        switch arch.uppercased() {
        case "AMD64": "x86_64"
        case "ARM64": "aarch64"
        case "X86": "i686"
        default: arch
        }
    }

    /// Writes lines to stdout as UTF-8 with `\n` line ends.
    static let outputWriter = """
    $out = New-Object IO.StreamWriter([Console]::OpenStandardOutput(), (New-Object Text.UTF8Encoding $false))
    $out.NewLine = "`n"
    """

    /// PowerShell expression: the folder of the run.
    static func runDir(_ runName: String) -> String {
        "(Join-Path $env:LOCALAPPDATA \(literal(runsFolder + "\\" + runName)))"
    }

    /// Reads the agent (gzip, base64 lines until `END`) from stdin and writes it to the run folder.
    /// Prints `sha=` (SHA-256 of the written program) and `size=`.
    static func installScript(marker: String, runName: String) -> String {
        """
        param($e)
        $ErrorActionPreference = 'Stop'
        \(outputWriter)
        $dir = \(runDir(runName))
        [void](New-Item -ItemType Directory -Force -Path $dir)
        $b = New-Object Text.StringBuilder
        while ($e.MoveNext()) {
            $l = [string]$e.Current
            if ($l -eq 'END') { break }
            [void]$b.Append($l.Trim())
        }
        $gz = [Convert]::FromBase64String($b.ToString())
        $zip = New-Object IO.Compression.GZipStream((New-Object IO.MemoryStream(,$gz)), [IO.Compression.CompressionMode]::Decompress)
        $path = Join-Path $dir \(literal(exeName))
        $f = [IO.File]::Create($path)
        $zip.CopyTo($f)
        $f.Close()
        $zip.Close()
        $out.WriteLine(\(literal(marker)))
        $out.WriteLine('sha=' + (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLower())
        $out.WriteLine('size=' + (Get-Item -LiteralPath $path).Length)
        $out.Flush()
        """
    }

    /// Remote command that starts the agent of a run.
    static func startCommand(runName: String, runID: String, lease: Int, maxDuration: Int) -> String {
        #"cd /d "%LOCALAPPDATA%\"# + runsFolder + "\\" + runName + #"" && .\"# + exeName
            + " --stdio --run-id \(runID) --run-dir . --lease \(lease) --max-duration \(maxDuration)"
    }

    /// PowerShell functions: `Find-Agent` gives the agent processes of one run id,
    /// `Stop-Agent` stops them and returns the count.
    static let stopAgentFunction = """
    function Find-Agent($id) {
        @(Get-CimInstance Win32_Process -Filter "Name='\(exeName)'" | Where-Object { ($_.CommandLine + ' ') -like ('* --run-id ' + $id + ' *') })
    }
    function Stop-Agent($id) {
        $n = 0
        foreach ($p in (Find-Agent $id)) {
            Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $p.ProcessId -Timeout 5 -ErrorAction SilentlyContinue
            $n++
        }
        $n
    }
    """

    /// Stops the agent of this run (if it still runs) and removes its folder.
    /// Prints `killed=` and `removed=` (1 or 0).
    static func cleanupScript(marker: String, runName: String, runID: String) -> String {
        """
        param($e)
        \(outputWriter)
        \(stopAgentFunction)
        $out.WriteLine(\(literal(marker)))
        $out.WriteLine('killed=' + (Stop-Agent \(literal(runID))))
        $dir = \(runDir(runName))
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        $out.WriteLine('removed=' + [int](-not (Test-Path -LiteralPath $dir)))
        $out.Flush()
        """
    }

    /// Removes the folders of old runs. Prints `removedDir=<name>` for each and `kept=`.
    /// A folder goes when its expiry (in the folder name) is before the clock of the host (its
    /// agent is stopped first), or when its agent started (`agent.pid`) and does not run now:
    /// the app stopped without cleanup. A folder without `agent.pid` can be an upload that is
    /// in progress, so it stays until its expiry.
    static func sweepScript(marker: String) -> String {
        """
        param($e)
        \(outputWriter)
        \(stopAgentFunction)
        $out.WriteLine(\(literal(marker)))
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $base = Join-Path $env:LOCALAPPDATA \(literal(runsFolder))
        $kept = 0
        foreach ($d in @(Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue)) {
            if ($d.Name -match '^(r[0-9a-f]+)-([0-9]+)$' -and ([long]$Matches[2] -lt $now -or
                    ((Test-Path -LiteralPath (Join-Path $d.FullName 'agent.pid')) -and (Find-Agent $Matches[1]).Count -eq 0))) {
                [void](Stop-Agent $Matches[1])
                Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
                if (-not (Test-Path -LiteralPath $d.FullName)) { $out.WriteLine('removedDir=' + $d.Name) } else { $kept++ }
            } else { $kept++ }
        }
        $out.WriteLine('kept=' + $kept)
        $out.Flush()
        """
    }
}
#endif
