#if os(macOS)
import Foundation

/// Checks for every value that goes into a remote command.
/// A value may contain only `[A-Za-z0-9/._-]`. So no quoting is needed.
public enum RemoteSafe {
    static let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/._-")

    static func invalid(_ what: String, _ value: String) -> SSHError {
        SSHError(kind: .invalidArgument, message: "The \(what) is not valid: \(value.prefix(60))")
    }

    /// An id, an owner name or a number text.
    public static func word(_ value: String, what: String = "value") throws -> String {
        guard !value.isEmpty, value.allSatisfy({ allowed.contains($0) }), !value.contains("/") else {
            throw invalid(what, value)
        }
        return value
    }

    /// An absolute path. No empty parts and no `..`.
    public static func path(_ value: String, what: String = "path") throws -> String {
        guard value.hasPrefix("/"), value.allSatisfy({ allowed.contains($0) }) else { throw invalid(what, value) }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !parts.contains(".."), !value.contains("//"), !value.hasSuffix("/") || value == "/" else {
            throw invalid(what, value)
        }
        return value
    }

    /// A base directory. It may start with `$HOME`.
    public static func baseDir(_ value: String) throws -> String {
        if value.hasPrefix("$HOME/") {
            _ = try path(String(value.dropFirst("$HOME".count)), what: "base directory")
            return value
        }
        return try path(value, what: "base directory")
    }

    /// A shell word for a path from `baseDir`. Double quotes keep `$HOME` working.
    static func shellBase(_ value: String) -> String { "\"\(value)\"" }

    /// Validate a host name for the ssh command line.
    public static func host(_ value: String) throws -> String {
        guard !value.isEmpty, !value.hasPrefix("-"),
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0)
                  || CharacterSet.controlCharacters.contains($0) || $0.value < 0x20 || $0.value == 0x7f })
        else { throw invalid("host", value) }
        return value
    }

    /// A directory made by `prepare`: `<base>/hoptrace-XXXXXX`.
    public static func runDir(_ value: String) throws -> String {
        _ = try path(value, what: "run directory")
        guard let last = value.split(separator: "/").last, last.hasPrefix("hoptrace-"), last.count > "hoptrace-".count
        else { throw invalid("run directory", value) }
        return value
    }
}
#endif
