#if os(macOS)
import Foundation
import Testing
@testable import HopTraceCore

/// A Linux host where ICMP is not permitted for the SSH user: HopTrace must tell the user
/// why it uses UDP, and not change the protocol silently.
@Suite struct RemoteICMPTests {
    /// Runs the detect script on this Mac as a fake Linux host: `uname` and `id` are fake
    /// programs, and `range` is the content of the ping_group_range file.
    func detectFakeLinux(range: String, groups: String, user: String = "bob") throws -> RemoteInfo {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("icmpt\(UUID().uuidString.prefix(8))")
        let bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let tools: [String: String] = [
            "uname": """
                #!/bin/sh
                case "$1" in -s) echo Linux;; -r) echo 6.1.0-test;; -m) echo x86_64;; esac
                """,
            "id": """
                #!/bin/sh
                case "$1" in -un) echo \(user);; -G) echo "\(groups)";; esac
                """,
        ]
        for (name, text) in tools {
            let path = bin.appendingPathComponent(name).path
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
        let rangeFile = root.appendingPathComponent("ping_group_range").path
        try range.write(toFile: rangeFile, atomically: true, encoding: .utf8)
        let base = root.appendingPathComponent("base").path
        try fm.createDirectory(atPath: base, withIntermediateDirectories: true)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", RemoteScripts.detect(bases: RemoteSafe.shellBase(try RemoteSafe.baseDir(base)),
                                                  pingGroupRangeFile: rangeFile)]
        p.environment = ["PATH": bin.path + ":/usr/bin:/bin", "HOME": root.path]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return try #require(RemoteInfo.fromDetect(SSHRunner.keyValues(String(decoding: data, as: UTF8.self))))
    }

    @Test func linuxHostWithoutICMPGivesAReason() throws {
        // The kernel default "1 0" (tab separated) permits no group.
        let info = try detectFakeLinux(range: "1\t0\n", groups: "1000 4 27")
        #expect(info.os == "Linux")
        #expect(!info.icmpPermitted)
        #expect(info.user == "bob")
        #expect(info.pingGroupRange == "1 0")
        let text = try #require(info.icmpProblem)
        #expect(text.contains("ICMP is not permitted for the user “bob”"))
        #expect(text.contains("HopTrace uses UDP"))
        #expect(text.contains("net.ipv4.ping_group_range (1 0)"))
        #expect(info.probeProtocol(for: .icmp) == .udp)
        #expect(info.probeProtocol(for: .udp) == .udp)
    }

    @Test func linuxHostWithICMPHasNoProblem() throws {
        let info = try detectFakeLinux(range: "0\t2147483647\n", groups: "1000 4 27")
        #expect(info.icmpPermitted)
        #expect(info.pingGroupRange == "0 2147483647")
        #expect(info.icmpProblem == nil)
        #expect(info.probeProtocol(for: .icmp) == .icmp)
    }

    @Test func supplementaryGroupInRangePermitsICMP() throws {
        let info = try detectFakeLinux(range: "27 27\n", groups: "1000 4 27")
        #expect(info.icmpPermitted)
        #expect(info.icmpProblem == nil)
    }

    @Test func problemTextWithoutUserOrRange() {
        // An older detect result: no user and no range.
        let info = RemoteInfo(os: "Linux", osVersion: "6.1", cpu: "x86_64", icmpPermitted: false, capNetRaw: false,
                              tools: [], hashTool: nil, baseDir: "/tmp")
        let text = info.icmpProblem ?? ""
        #expect(text.hasPrefix("ICMP is not permitted for this user on this host. HopTrace uses UDP."))
        #expect(text.contains("net.ipv4.ping_group_range"))
    }

    @Test func windowsAndMacHostsHaveNoICMPProblem() {
        let mac = RemoteInfo(os: "Darwin", osVersion: "25", cpu: "arm64", icmpPermitted: true, capNetRaw: false,
                             tools: [], hashTool: nil, baseDir: "/tmp")
        #expect(mac.icmpProblem == nil)
        // A Windows host with a problem cannot start; its own problem text tells why.
        let win = RemoteInfo(os: "Windows", osVersion: "10", cpu: "x86_64", icmpPermitted: false, capNetRaw: false,
                             tools: [], hashTool: nil, baseDir: nil,
                             windows: WindowsInfo(osName: "Windows 11", psVersion: "5.1",
                                                  languageMode: "ConstrainedLanguage", shellIsCmd: true))
        #expect(win.icmpProblem == nil)
    }

    /// Real hosts (`HOPTRACE_SSH_HOSTS=host1,host2`): detect agrees with an independent check
    /// of all groups of the user, and a host without ICMP gives a reason.
    @Test(.enabled(if: !SSHRealHostTests.hosts.isEmpty)) func realHostsGiveTheICMPReason() async throws {
        for host in SSHRealHostTests.hosts {
            let r = SSHRunner()
            let info = try await r.detect(host: host)
            guard info.os == "Linux" else { continue }
            let check = try await r.runScript(host: host, script: """
                awk -v g="$(id -G)" '{ n = split(g, a, " "); ok = 0
                  for (i = 1; i <= n; i++) if (a[i] + 0 >= $1 && a[i] + 0 <= $2) ok = 1
                  print ok }' /proc/sys/net/ipv4/ping_group_range
                """)
            let permitted = check.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            print("REAL \(host): user=\(info.user ?? "-") range=\(info.pingGroupRange ?? "-") permitted=\(permitted)")
            #expect(info.icmpPermitted == permitted, "\(host)")
            #expect(info.user != nil, "\(host)")
            #expect(info.pingGroupRange != nil, "\(host)")
            #expect((info.icmpProblem == nil) == permitted, "\(host)")
            #expect(info.probeProtocol(for: .icmp) == (permitted ? .icmp : .udp), "\(host)")
            if let problem = info.icmpProblem { print("REAL \(host) notice: \(problem)") }
        }
    }
}
#endif
