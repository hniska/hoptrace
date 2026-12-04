#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif
import Synchronization

/// Token bucket per router, shared by all targets.
///
/// Routers often send at most ~1 ICMP error (Time Exceeded, Port Unreachable) per second
/// to one peer. Without a budget, the first hops (shared by every target) show false loss.
/// When the budget of a router is used up, a probe to an intermediate hop is not sent and
/// the hop is stored as `notProbed`, which statistics ignore.
///
/// A UDP probe to the destination also causes an ICMP error. It is always sent, but it
/// uses a token (`charge`), so that the probes of other targets that go through that
/// router (for example the gateway) back off.
public final class ResponderBudget: Sendable {
    private struct Bucket {
        var tokens: Double
        var last: TimeInterval
    }

    private let buckets = Mutex<[IPAddr: Bucket]>([:])
    private let config = Mutex<(rate: Double, burst: Double)>((1.0, 6.0))

    public init(rate: Double = 1.0, burst: Double = 6) {
        config.withLock { $0 = (rate, burst) }
    }

    public func configure(rate: Double, burst: Double) {
        config.withLock { $0 = (rate, max(1, burst)) }
    }

    /// Takes one token for `responder`. Returns false when the budget is used up.
    public func take(_ responder: IPAddr, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let (rate, burst) = config.withLock { $0 }
        if rate <= 0 { return true }
        return buckets.withLock { b in
            var bucket = b[responder] ?? Bucket(tokens: burst, last: now)
            bucket.tokens = min(burst, bucket.tokens + (now - bucket.last) * rate)
            bucket.last = now
            let ok = bucket.tokens >= 1
            if ok { bucket.tokens -= 1 }
            b[responder] = bucket
            return ok
        }
    }

    /// Uses one token for `responder` also when the budget is used up. The debt has a
    /// limit of one burst.
    public func charge(_ responder: IPAddr, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let (rate, burst) = config.withLock { $0 }
        if rate <= 0 { return }
        buckets.withLock { b in
            var bucket = b[responder] ?? Bucket(tokens: burst, last: now)
            bucket.tokens = max(-burst, min(burst, bucket.tokens + (now - bucket.last) * rate) - 1)
            bucket.last = now
            b[responder] = bucket
        }
    }
}
