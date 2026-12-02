//go:build !windows

package main

import (
	"context"
	"net/netip"
	"time"
)

// This build is a simulated network. It is for tests on other systems only.

const simulated = true

type simProber struct{}

func newPlatformProber() (Prober, error) { return simProber{}, nil }

func icmpPermittedPlatform() bool { return true }

func (simProber) Probe(ctx context.Context, r ProbeRequest) Outcome {
	var o Outcome
	rtt := float64(r.TTL)
	if r.TTL <= 3 {
		o = Outcome{Tag: outTimeExceeded, Addr: netip.AddrFrom4([4]byte{10, 99, 0, byte(r.TTL)}), RTT: rtt}
	} else {
		rtt = 5
		if r.Proto == "udp" {
			o = Outcome{Tag: outUnreachable, Code: 3, Addr: r.Dest, RTT: rtt}
		} else {
			o = Outcome{Tag: outEchoReply, Addr: r.Dest, RTT: rtt}
		}
	}
	select {
	case <-time.After(time.Duration(rtt * float64(time.Millisecond))):
	case <-ctx.Done():
	}
	return o
}

func (simProber) Release(UUID) {}
func (simProber) Shutdown()    {}
