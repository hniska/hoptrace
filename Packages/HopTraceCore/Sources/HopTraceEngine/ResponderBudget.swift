#if os(Linux)
import FoundationEssentials
#else
import Foundation
#endif
import Synchronization

/// Token bucket per intermediate router, shared by all targets.
///
/// Routers often send at most ~1 ICMP Time Exceeded per second to one peer. Without a
/// budget, the first hops (shared by every target) show false loss. When the budget of a
/// router is used up, the probe is not sent and the hop is stored as `notProbed`, which
/// statistics ignore.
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
}
