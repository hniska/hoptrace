#if os(macOS)
import Foundation

/// An error from the SSH runner. `message` is a short text for the user.
public struct SSHError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Kind: Sendable, Equatable {
        case unknownHostKey, changedHostKey, authenticationFailed
        case connectionFailed, dnsFailure, other
        case invalidArgument, scriptFailed, noMarker, integrity
    }

    public let kind: Kind
    public let message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }

    /// A permanent error does not go away when you retry. The user must act.
    public var isPermanent: Bool {
        switch kind {
        case .unknownHostKey, .changedHostKey, .authenticationFailed, .invalidArgument: true
        case .connectionFailed, .dnsFailure, .other, .scriptFailed, .noMarker, .integrity: false
        }
    }

    public var description: String { message }

    /// Classify the stderr text of an ssh run that ended with exit status 255.
    public static func classify(host: String, stderr: String) -> SSHError {
        let s = stderr.lowercased()
        func has(_ needles: String...) -> Bool { needles.contains { s.contains($0) } }
        if has("remote host identification has changed", "host key for") && has("changed", "offending") {
            return SSHError(kind: .changedHostKey, message:
                "The host key of \(host) has changed. Do not connect. Ask the owner of the host if this is expected. Then remove the old key with: ssh-keygen -R \(host)")
        }
        if has("no ") && has("host key is known") || has("host key verification failed") {
            return SSHError(kind: .unknownHostKey, message:
                "The host key of \(host) is not known. Open Terminal and run: ssh \(host) . Check the key and accept it. Then try again.")
        }
        if has("permission denied") {
            return SSHError(kind: .authenticationFailed, message:
                "Login to \(host) failed. The server did not accept your SSH key. Check that the key is loaded in ssh-agent and that the server accepts it.")
        }
        if has("could not resolve hostname", "name or service not known", "nodename nor servname",
               "temporary failure in name resolution") {
            return SSHError(kind: .dnsFailure, message:
                "The name \(host) cannot be found. Check the host name and your DNS.")
        }
        if has("connection refused") {
            return SSHError(kind: .connectionFailed, message:
                "\(host) refused the connection. The SSH service may be off.")
        }
        if has("timed out", "no route to host", "network is unreachable", "host is down",
               "connection closed by", "connection reset") {
            return SSHError(kind: .connectionFailed, message:
                "Cannot reach \(host). Check the network. The host may be off.")
        }
        let line = stderr.split(whereSeparator: \.isNewline).last.map(String.init) ?? "no message"
        return SSHError(kind: .other, message: "SSH to \(host) failed: \(line)")
    }
}
#endif
