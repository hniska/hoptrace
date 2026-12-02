package main

import (
	"context"
	"fmt"
	"net/netip"
	"os"
	"strconv"
	"time"
)

// probeTest is a hidden mode for manual tests:
// --probe-test <ip> <icmp|udp> [maxTTL]
// It prints one line for each TTL and stops when the destination answers.
func probeTest(args []string) {
	if len(args) < 2 {
		fail(2, "usage: --probe-test <ip> <icmp|udp> [maxTTL]")
	}
	dest, err := netip.ParseAddr(args[0])
	if err != nil {
		fail(2, "bad address: %v", err)
	}
	dest = dest.Unmap()
	proto := args[1]
	if proto != "icmp" && proto != "udp" {
		fail(2, "bad protocol: %s", proto)
	}
	maxTTL := 30
	if len(args) > 2 {
		if maxTTL, err = strconv.Atoi(args[2]); err != nil || maxTTL < 1 || maxTTL > 255 {
			fail(2, "bad maxTTL")
		}
	}
	if proto == "udp" {
		maxTTL = min(maxTTL, udpMaxTTL)
	}
	p, err := newPlatformProber()
	if err != nil {
		fail(1, "cannot start probes: %v", err)
	}
	defer p.Shutdown()
	flow := UUID{1}
	for ttl := 1; ttl <= maxTTL; ttl++ {
		o := p.Probe(context.Background(), ProbeRequest{
			Dest: dest, TTL: ttl, Round: 0, Flow: flow, Proto: proto, UDPPort: 33434,
			Timeout: 1500 * time.Millisecond, PayloadLength: 32,
		})
		fmt.Fprintf(os.Stdout, "%d %s\n", ttl, describe(o))
		if o.Tag == outEchoReply || (o.Tag == outUnreachable && o.Addr.Unmap() == dest) {
			break
		}
	}
}

func describe(o Outcome) string {
	switch o.Tag {
	case outTimeout:
		return "timeout"
	case outNotProbed:
		return "notProbed"
	case outFailed:
		return "failed: " + o.Msg
	case outEchoReply:
		return fmt.Sprintf("echoReply from %s rtt %.2f ms", o.Addr, o.RTT)
	case outTimeExceeded:
		return fmt.Sprintf("timeExceeded from %s rtt %.2f ms", o.Addr, o.RTT)
	case outUnreachable:
		return fmt.Sprintf("unreachable code %d from %s rtt %.2f ms", o.Code, o.Addr, o.RTT)
	}
	return "unknown"
}
