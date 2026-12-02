//go:build windows

package main

import (
	"context"
	"encoding/binary"
	"fmt"
	"net/netip"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

const simulated = false

var (
	modIphlpapi         = windows.NewLazySystemDLL("iphlpapi.dll")
	procIcmpCreateFile  = modIphlpapi.NewProc("IcmpCreateFile")
	procIcmp6CreateFile = modIphlpapi.NewProc("Icmp6CreateFile")
	procIcmpCloseHandle = modIphlpapi.NewProc("IcmpCloseHandle")
	procIcmpSendEcho2Ex = modIphlpapi.NewProc("IcmpSendEcho2Ex")
	procIcmp6SendEcho2  = modIphlpapi.NewProc("Icmp6SendEcho2")
	modWs2              = windows.NewLazySystemDLL("ws2_32.dll")
	procIoctlsocket     = modWs2.NewProc("ioctlsocket")
)

const (
	replyBufferSize = 4096
	maxIcmpCalls    = 64
	fionbio         = 0x8004667e
	ipTTLOption     = 4 // IP_TTL
	ipv6UnicastHops = 4 // IPV6_UNICAST_HOPS
)

// winProber sends probes with the Windows ICMP API (ICMP) and with UDP sockets.
type winProber struct {
	sem   chan struct{}
	mu    sync.Mutex
	flows map[flowKey]*udpFlow
}

type flowKey struct {
	flow UUID
	v6   bool
}

func newPlatformProber() (Prober, error) {
	var data windows.WSAData
	if err := windows.WSAStartup(0x0202, &data); err != nil {
		return nil, fmt.Errorf("WSAStartup: %w", err)
	}
	return &winProber{sem: make(chan struct{}, maxIcmpCalls), flows: map[flowKey]*udpFlow{}}, nil
}

func icmpPermittedPlatform() bool { return true }

func (p *winProber) Probe(ctx context.Context, r ProbeRequest) Outcome {
	if ctx.Err() != nil {
		return Outcome{Tag: outTimeout}
	}
	if r.Proto == "udp" {
		return p.probeUDP(r)
	}
	return p.probeICMP(ctx, r)
}

func (p *winProber) Release(flow UUID) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for k, f := range p.flows {
		if k.flow == flow {
			f.close()
			delete(p.flows, k)
		}
	}
}

func (p *winProber) Shutdown() {
	p.mu.Lock()
	defer p.mu.Unlock()
	for k, f := range p.flows {
		f.close()
		delete(p.flows, k)
	}
}

// ---- ICMP ----

type ipOptionInformation struct {
	TTL         uint8
	TOS         uint8
	Flags       uint8
	OptionsSize uint8
	OptionsData uintptr
}

type sockaddrIn6 struct {
	Family   uint16
	Port     uint16
	Flowinfo uint32
	Addr     [16]byte
	ScopeID  uint32
}

func payloadBytes(n int) []byte {
	n = max(0, min(n, 1400))
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(0x48 + i)
	}
	return b
}

func (p *winProber) probeICMP(ctx context.Context, r ProbeRequest) Outcome {
	select {
	case p.sem <- struct{}{}:
		defer func() { <-p.sem }()
	case <-ctx.Done():
		return Outcome{Tag: outTimeout}
	}
	dest := r.Dest.Unmap()
	payload := payloadBytes(r.PayloadLength)
	if len(payload) == 0 {
		payload = []byte{0}
	}
	opts := ipOptionInformation{TTL: uint8(r.TTL)}
	reply := make([]byte, replyBufferSize)
	timeoutMs := uintptr(max(1, r.Timeout.Milliseconds()))

	var h uintptr
	var n uintptr
	var callErr syscall.Errno
	var start time.Time
	if dest.Is4() {
		h, _, _ = procIcmpCreateFile.Call()
		if h == 0 || h == ^uintptr(0) {
			return Outcome{Tag: outFailed, Msg: "IcmpCreateFile failed"}
		}
		defer procIcmpCloseHandle.Call(h)
		a := dest.As4()
		d := uintptr(binary.LittleEndian.Uint32(a[:]))
		start = time.Now()
		var e error
		n, _, e = procIcmpSendEcho2Ex.Call(h, 0, 0, 0, 0, d,
			uintptr(unsafe.Pointer(&payload[0])), uintptr(len(payload)),
			uintptr(unsafe.Pointer(&opts)), uintptr(unsafe.Pointer(&reply[0])), uintptr(len(reply)), timeoutMs)
		callErr, _ = e.(syscall.Errno)
	} else {
		h, _, _ = procIcmp6CreateFile.Call()
		if h == 0 || h == ^uintptr(0) {
			return Outcome{Tag: outFailed, Msg: "Icmp6CreateFile failed"}
		}
		defer procIcmpCloseHandle.Call(h)
		src := sockaddrIn6{Family: windows.AF_INET6}
		dst := sockaddrIn6{Family: windows.AF_INET6, Addr: dest.As16()}
		start = time.Now()
		var e error
		n, _, e = procIcmp6SendEcho2.Call(h, 0, 0, 0,
			uintptr(unsafe.Pointer(&src)), uintptr(unsafe.Pointer(&dst)),
			uintptr(unsafe.Pointer(&payload[0])), uintptr(len(payload)),
			uintptr(unsafe.Pointer(&opts)), uintptr(unsafe.Pointer(&reply[0])), uintptr(len(reply)), timeoutMs)
		callErr, _ = e.(syscall.Errno)
	}
	rtt := float64(time.Since(start).Microseconds()) / 1000
	if n == 0 {
		return mapICMPError(uint32(callErr))
	}
	if dest.Is4() {
		from := netip.AddrFrom4([4]byte(reply[0:4]))
		status := binary.LittleEndian.Uint32(reply[4:8])
		return mapICMPStatus(status, from, rtt)
	}
	// ICMPV6_ECHO_REPLY is packed: the address is 26 bytes, then status and RTT.
	from := netip.AddrFrom16([16]byte(reply[6:22]))
	status := binary.LittleEndian.Uint32(reply[26:30])
	return mapICMPStatus(status, from, rtt)
}

// mapICMPError maps the error of a call that gave no reply.
func mapICMPError(errno uint32) Outcome {
	switch errno {
	case ipReqTimedOut:
		return Outcome{Tag: outTimeout}
	}
	return Outcome{Tag: outFailed, Msg: fmt.Sprintf("Windows ICMP error %d", errno)}
}

// ---- UDP ----

type udpFlow struct {
	mu           sync.Mutex // One probe in flight for each socket.
	fd           windows.Handle
	v6           bool
	recentMaxRTT time.Duration
}

func (f *udpFlow) close() {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.fd != 0 {
		windows.Closesocket(f.fd)
		f.fd = 0
	}
}

func (p *winProber) flow(r ProbeRequest) (*udpFlow, error) {
	key := flowKey{flow: r.Flow, v6: r.Dest.Unmap().Is6()}
	p.mu.Lock()
	defer p.mu.Unlock()
	if f := p.flows[key]; f != nil {
		return f, nil
	}
	af := windows.AF_INET
	var sa windows.Sockaddr = &windows.SockaddrInet4{}
	if key.v6 {
		af = windows.AF_INET6
		sa = &windows.SockaddrInet6{}
	}
	fd, err := windows.Socket(af, windows.SOCK_DGRAM, windows.IPPROTO_UDP)
	if err != nil {
		return nil, err
	}
	if err := windows.Bind(fd, sa); err != nil {
		windows.Closesocket(fd)
		return nil, err
	}
	f := &udpFlow{fd: fd, v6: key.v6}
	p.flows[key] = f
	return f, nil
}

func setNonBlocking(fd windows.Handle, on bool) {
	var v uint32
	if on {
		v = 1
	}
	procIoctlsocket.Call(uintptr(fd), uintptr(fionbio), uintptr(unsafe.Pointer(&v)))
}

// recvFrom reads one datagram or one queued error. It gives the sender address too.
func (f *udpFlow) recvFrom(buf []byte) (int, netip.Addr, error) {
	var from windows.RawSockaddrAny
	fromLen := int32(unsafe.Sizeof(from))
	wb := windows.WSABuf{Len: uint32(len(buf)), Buf: &buf[0]}
	var got, flags uint32
	err := windows.WSARecvFrom(f.fd, &wb, 1, &got, &flags, &from, &fromLen, nil, nil)
	return int(got), sockaddrToAddr(&from), err
}

func sockaddrToAddr(from *windows.RawSockaddrAny) netip.Addr {
	switch from.Addr.Family {
	case windows.AF_INET:
		sa := (*windows.RawSockaddrInet4)(unsafe.Pointer(from))
		return netip.AddrFrom4(sa.Addr)
	case windows.AF_INET6:
		sa := (*windows.RawSockaddrInet6)(unsafe.Pointer(from))
		return netip.AddrFrom16(sa.Addr).Unmap()
	}
	return netip.Addr{}
}

// drain reads and drops all errors that are already queued, so that a late
// reply is not given to the next TTL.
func (f *udpFlow) drain() {
	setNonBlocking(f.fd, true)
	defer setNonBlocking(f.fd, false)
	buf := make([]byte, 2048)
	for i := 0; i < 64; i++ {
		_, _, err := f.recvFrom(buf)
		if en, ok := err.(syscall.Errno); ok && en == wsaeWouldBlock {
			return
		}
	}
}

func (p *winProber) probeUDP(r ProbeRequest) Outcome {
	f, err := p.flow(r)
	if err != nil {
		return Outcome{Tag: outFailed, Msg: err.Error()}
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.fd == 0 {
		return Outcome{Tag: outTimeout}
	}
	dest := r.Dest.Unmap()
	f.drain()
	if f.v6 {
		err = windows.SetsockoptInt(f.fd, windows.IPPROTO_IPV6, ipv6UnicastHops, r.TTL)
	} else {
		err = windows.SetsockoptInt(f.fd, windows.IPPROTO_IP, ipTTLOption, r.TTL)
	}
	if err != nil {
		return Outcome{Tag: outFailed, Msg: err.Error()}
	}
	wait := udpWait(r.Timeout, f.recentMaxRTT)
	if err := windows.SetsockoptInt(f.fd, windows.SOL_SOCKET, windows.SO_RCVTIMEO, int(max(1, wait.Milliseconds()))); err != nil {
		return Outcome{Tag: outFailed, Msg: err.Error()}
	}
	payload := payloadBytes(12 + r.TTL)
	var to windows.Sockaddr
	if f.v6 {
		to = &windows.SockaddrInet6{Port: int(r.UDPPort), Addr: dest.As16()}
	} else {
		to = &windows.SockaddrInet4{Port: int(r.UDPPort), Addr: dest.As4()}
	}
	start := time.Now()
	if err := windows.Sendto(f.fd, payload, 0, to); err != nil {
		return Outcome{Tag: outFailed, Msg: err.Error()}
	}
	buf := make([]byte, 2048)
	n, from, err := f.recvFrom(buf)
	rtt := time.Since(start)
	ms := float64(rtt.Microseconds()) / 1000
	var o Outcome
	if err == nil {
		_ = n
		o = Outcome{Tag: outEchoReply, Addr: from, RTT: ms}
	} else if en, ok := err.(syscall.Errno); ok {
		if oc, ok := mapUDPError(uint32(en), from, ms); ok {
			o = oc
		} else {
			o = Outcome{Tag: outFailed, Msg: fmt.Sprintf("Windows socket error %d", uint32(en))}
		}
	} else {
		o = Outcome{Tag: outFailed, Msg: err.Error()}
	}
	if isReply(o) && (!o.Addr.IsValid()) {
		// The system gave no sender address: the report cannot be used.
		return Outcome{Tag: outFailed, Msg: "reply without sender address"}
	}
	if isReply(o) {
		f.recentMaxRTT = max(rtt, f.recentMaxRTT-f.recentMaxRTT/16)
	}
	return o
}
