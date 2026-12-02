package main

import (
	"context"
	"fmt"
	"net/netip"
	"time"
)

// ProbeRequest is one probe.
type ProbeRequest struct {
	Dest          netip.Addr
	TTL           int
	Round         int
	Flow          UUID
	Proto         string // "icmp" or "udp"
	UDPPort       uint16
	Timeout       time.Duration
	PayloadLength int
}

// Prober sends one probe and waits for the result. Tests use a fake.
type Prober interface {
	Probe(ctx context.Context, r ProbeRequest) Outcome
	// Release frees the resources of a flow (for example the UDP socket).
	Release(flow UUID)
	// Shutdown frees all resources.
	Shutdown()
}

// Windows ICMP status codes (IP_STATUS).
const (
	ipSuccess             = 0
	ipDestNetUnreachable  = 11002
	ipDestHostUnreachable = 11003
	ipDestProtUnreachable = 11004
	ipDestPortUnreachable = 11005
	ipReqTimedOut         = 11010
	ipTTLExpiredTransit   = 11013
	ipTTLExpiredReassem   = 11014
	ipDestProhibited      = 11040
	ipDestScopeMismatch   = 11045
	ipHopLimitExceeded    = 11041
)

// mapICMPStatus turns a Windows ICMP status into an outcome.
func mapICMPStatus(status uint32, from netip.Addr, rtt float64) Outcome {
	switch status {
	case ipSuccess:
		return Outcome{Tag: outEchoReply, Addr: from, RTT: rtt}
	case ipTTLExpiredTransit, ipTTLExpiredReassem, ipHopLimitExceeded:
		return Outcome{Tag: outTimeExceeded, Addr: from, RTT: rtt}
	case ipDestNetUnreachable:
		return Outcome{Tag: outUnreachable, Code: 0, Addr: from, RTT: rtt}
	case ipDestHostUnreachable:
		return Outcome{Tag: outUnreachable, Code: 1, Addr: from, RTT: rtt}
	case ipDestProtUnreachable:
		return Outcome{Tag: outUnreachable, Code: 2, Addr: from, RTT: rtt}
	case ipDestPortUnreachable:
		return Outcome{Tag: outUnreachable, Code: 3, Addr: from, RTT: rtt}
	case ipDestProhibited, ipDestScopeMismatch:
		return Outcome{Tag: outUnreachable, Code: 0, Addr: from, RTT: rtt}
	case ipReqTimedOut:
		return Outcome{Tag: outTimeout}
	}
	return Outcome{Tag: outFailed, Msg: fmt.Sprintf("Windows ICMP status %d", status)}
}

// UDP socket errors that Windows gives for ICMP errors.
const (
	wsaeWouldBlock  = 10035
	wsaeNetUnreach  = 10051
	wsaeNetReset    = 10052
	wsaeConnReset   = 10054
	wsaeTimedOut    = 10060
	wsaeHostUnreach = 10065
)

// mapUDPError turns a receive error number into an outcome. ok is false for an
// error that is not an ICMP report.
func mapUDPError(errno uint32, from netip.Addr, rtt float64) (Outcome, bool) {
	switch errno {
	case wsaeNetReset:
		return Outcome{Tag: outTimeExceeded, Addr: from, RTT: rtt}, true
	case wsaeConnReset:
		return Outcome{Tag: outUnreachable, Code: 3, Addr: from, RTT: rtt}, true
	case wsaeHostUnreach:
		return Outcome{Tag: outUnreachable, Code: 1, Addr: from, RTT: rtt}, true
	case wsaeNetUnreach:
		return Outcome{Tag: outUnreachable, Code: 0, Addr: from, RTT: rtt}, true
	case wsaeTimedOut, wsaeWouldBlock:
		return Outcome{Tag: outTimeout}, true
	}
	return Outcome{}, false
}

// udpWait is the wait time for one UDP probe: 4 times the largest recent RTT,
// but at least 500 ms and at most the timeout.
func udpWait(timeout, recentMaxRTT time.Duration) time.Duration {
	return min(timeout, max(500*time.Millisecond, 4*recentMaxRTT))
}
