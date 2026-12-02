#if os(macOS)
import Foundation

/// The agent for Windows hosts: a PowerShell script that the app sends through SSH.
/// It writes nothing to disk.
///
/// How it starts. The SSH command runs in `cmd.exe` (the default shell of Windows OpenSSH):
/// `powershell … -Command <stub>`. The stub has no quotes and no `cmd.exe` special
/// characters. It reads one line with a line count N from stdin, then N lines of script,
/// and runs the script. The script then reads the protocol lines from the same stdin.
///
/// Stdin goes through `$input`. Windows PowerShell 5.1 reads the redirected stdin itself
/// (to fill `$input`), so `[Console]::OpenStandardInput()` does not get lines that come
/// after the start (tested on Windows 11).
///
/// Windows does not stop the process when the SSH connection closes (tested). The agent
/// stops by itself: end of stdin, no heartbeat for `lease` seconds, or the deadline. The
/// command line holds `hoptrace-<run id>-<expiry>`, so cleanup and sweep find the process.
///
/// Protocol (lines, words separated by one space; ASCII):
///
/// App to agent:
/// - `P <id> <ip> <ttl> <timeout ms> <size>`: send one ICMP echo with this TTL
/// - `R <id> <host>`: resolve a host name
/// - `H`: heartbeat (renews the lease)
/// - `S`: stop
///
/// Agent to app (after the line `HOPTRACE-WIN 1`):
/// - `I <pid> <PowerShell version> <language mode> <CPU> <OS version>`
/// - `P <id> <IPStatus> <address> <rtt ms>` and `PE <id> <message>`
/// - `R <id> <ip>,<ip>,…` and `RE <id> <message>`
/// - `B <reason> [message]`: last line. Reason: stop, lease, deadline, stdinClosed, error
/// - `L <text>`: log text
///
/// Lines and not JSON: `ConvertFrom-Json` is slow in Windows PowerShell 5.1, and a busy
/// loop makes the measured round-trip times longer.
public enum WindowsAgent {
    public static let magic = "HOPTRACE-WIN 1"
    public static let protocolVersion = 1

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

    /// Tag of an agent run: `<run id>-<expiry, Unix seconds>`.
    static func agentTag(runID: String, expiry: Int) -> String { "\(runID)-\(expiry)" }

    /// Stdin for the stub: the line count, then the script lines.
    static func payload(script: String) -> Data {
        let lines = script.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return Data((["\(lines.count)"] + lines).joined(separator: "\n").utf8 + [0x0a])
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

    static func cleanupScript(marker: String, runID: String) -> String {
        """
        param($e)
        \(outputWriter)
        $out.WriteLine(\(literal(marker)))
        $n = 0
        foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'")) {
            if ($p.CommandLine -like \(literal("*hoptrace-\(runID)-*"))) {
                Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
                $n++
            }
        }
        $out.WriteLine('killed=' + $n)
        $out.Flush()
        """
    }

    /// Stops agents whose expiry (in the command line) is before the clock of the host.
    static func sweepScript(marker: String) -> String {
        """
        param($e)
        \(outputWriter)
        $out.WriteLine(\(literal(marker)))
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $kept = 0
        foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'")) {
            if ($p.CommandLine -match 'hoptrace-(r[0-9a-f]+)-([0-9]+)') {
                if ([long]$Matches[2] -lt $now) {
                    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
                    $out.WriteLine('removedDir=' + $Matches[1])
                } else { $kept++ }
            }
        }
        $out.WriteLine('kept=' + $kept)
        $out.Flush()
        """
    }

    /// The agent script with its settings.
    static func agentScript(runID: String, lease: Int, maxDuration: Int) -> String {
        """
        param($e)
        # HOPTRACE-AGENT for Windows. Run id \(runID).
        $Lease = \(lease)
        $MaxDuration = \(maxDuration)
        """ + "\n" + agentBody
    }

    static let agentBody = #"""
    $ErrorActionPreference = 'Stop'
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $out = New-Object IO.StreamWriter([Console]::OpenStandardOutput(), (New-Object Text.UTF8Encoding $false))
    $out.NewLine = "`n"
    function Say([string]$line) { $out.WriteLine($line); $out.Flush() }
    function Clean([string]$t) { if ($null -eq $t) { return '' }; return ($t -replace '[\r\n]+', ' ').Trim() }
    function Inner($task) {
        $x = $task.Exception
        while ($null -ne $x.InnerException) { $x = $x.InnerException }
        return Clean $x.Message
    }
    function Bye([string]$reason, [string]$msg) {
        Say (('B ' + $reason + ' ' + (Clean $msg)).Trim())
        $out.Flush()
        [Environment]::Exit(0)
    }

    Say 'HOPTRACE-WIN 1'
    Say ('I ' + $PID + ' ' + $PSVersionTable.PSVersion + ' ' + $ExecutionContext.SessionState.LanguageMode + ' ' + $env:PROCESSOR_ARCHITECTURE + ' ' + [Environment]::OSVersion.Version)

    # A second runspace reads stdin. The main loop waits for lines and replies together.
    $queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
    $signal = New-Object Threading.SemaphoreSlim 0
    $reader = [PowerShell]::Create()
    [void]$reader.AddScript({
        param($e, $queue, $signal)
        try {
            while ($e.MoveNext()) { $queue.Enqueue([string]$e.Current); [void]$signal.Release() }
        } catch { }
        $queue.Enqueue([string][char]0)
        [void]$signal.Release()
    }).AddArgument($e).AddArgument($queue).AddArgument($signal)
    [void]$reader.BeginInvoke()

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $lastBeat = 0.0
    # Probe and resolve tasks, then the stdin wait as the last item. WaitAny gives the
    # lowest index, so finished probes come before new input.
    $tasks = New-Object 'System.Collections.Generic.List[System.Threading.Tasks.Task]'
    $jobs = New-Object 'System.Collections.Generic.Dictionary[System.Threading.Tasks.Task,object]'
    $wait = $signal.WaitAsync()
    $tasks.Add($wait)
    $buffers = @{}
    $endOfInput = [string][char]0

    # Writes the reply of the finished task at index $i. $now is the time when the wait ended.
    function Finish([int]$i, [double]$now) {
        $t = $tasks[$i]
        $job = $jobs[$t]
        $tasks.RemoveAt($i)
        [void]$jobs.Remove($t)
        if ($job.Kind -eq 'P') {
            $job.Ping.Dispose()
            if ($t.IsFaulted) { $out.WriteLine('PE ' + $job.Id + ' ' + (Inner $t)) }
            else {
                $r = $t.Result
                $out.WriteLine('P ' + $job.Id + ' ' + $r.Status + ' ' + $r.Address + ' ' + ($now - $job.Start).ToString('0.000', $inv))
            }
        } elseif ($t.IsFaulted) { $out.WriteLine('RE ' + $job.Id + ' ' + (Inner $t)) }
        else { $out.WriteLine(('R ' + $job.Id + ' ' + (@($t.Result | ForEach-Object { $_.ToString() }) -join ',')).Trim()) }
    }

    # Writes the replies of all finished tasks. Returns at once when none is finished.
    function Drain([int]$first, [double]$now) {
        $i = $first
        $n = 0
        while ($i -ge 0 -and $i -lt $tasks.Count - 1) {
            Finish $i $now
            $n++
            $i = [Threading.Tasks.Task]::WaitAny($tasks.ToArray(), 0)
            $now = $clock.Elapsed.TotalMilliseconds
        }
        if ($n -gt 0) { $out.Flush() }
    }

    function Add($task, $job) {
        $tasks.Insert($tasks.Count - 1, $task)
        $jobs[$task] = $job
    }

    try {
        while ($true) {
            $i = [Threading.Tasks.Task]::WaitAny($tasks.ToArray(), 1000)
            # Read the clock first: the time of a reply is the time when the wait ends.
            Drain $i $clock.Elapsed.TotalMilliseconds
            if ($wait.IsCompleted) {
                $wait = $signal.WaitAsync()
                $tasks[$tasks.Count - 1] = $wait
                $line = $null
                while ($queue.TryDequeue([ref]$line)) {
                    if ($line -eq $endOfInput) { Bye 'stdinClosed' '' }
                    $f = $line.Split(' ')
                    if ($f[0] -eq 'P' -and $f.Count -ge 6) {
                        if ($jobs.Count -ge 4000) { Say ('PE ' + $f[1] + ' too many probes in progress'); continue }
                        $ping = New-Object Net.NetworkInformation.Ping
                        try {
                            $opt = New-Object Net.NetworkInformation.PingOptions -ArgumentList ([int]$f[3]), $false
                            $buf = $buffers[$f[5]]
                            if ($null -eq $buf) { $buf = New-Object byte[] ([int]$f[5]); $buffers[$f[5]] = $buf }
                            $ip = [Net.IPAddress]::Parse($f[2])
                            $start = $clock.Elapsed.TotalMilliseconds
                            $task = $ping.SendPingAsync($ip, [int]$f[4], $buf, $opt)
                            Add $task @{ Kind = 'P'; Id = $f[1]; Start = $start; Ping = $ping }
                        } catch {
                            $ping.Dispose()
                            Say ('PE ' + $f[1] + ' ' + (Clean $_.Exception.Message))
                        }
                        # A near hop can reply before the next line is read.
                        Drain ([Threading.Tasks.Task]::WaitAny($tasks.ToArray(), 0)) $clock.Elapsed.TotalMilliseconds
                    } elseif ($f[0] -eq 'R' -and $f.Count -ge 3) {
                        try { Add ([Net.Dns]::GetHostAddressesAsync($f[2])) @{ Kind = 'R'; Id = $f[1] } }
                        catch { Say ('RE ' + $f[1] + ' ' + (Clean $_.Exception.Message)) }
                    } elseif ($f[0] -eq 'H') {
                        $lastBeat = $clock.Elapsed.TotalSeconds
                    } elseif ($f[0] -eq 'S') {
                        Bye 'stop' ''
                    } elseif ($line.Length -gt 0) {
                        Say ('L unknown message: ' + (Clean $line))
                    }
                }
            }
            $secs = $clock.Elapsed.TotalSeconds
            if ($secs - $lastBeat -gt $Lease) { Bye 'lease' '' }
            if ($secs -gt $MaxDuration) { Bye 'deadline' '' }
        }
    } catch {
        Bye 'error' $_.Exception.Message
    }
    """#
}
#endif
