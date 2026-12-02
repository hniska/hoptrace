package main

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"time"
)

// chooseAddr picks the address to probe. It keeps the current one while DNS still
// returns it. Family "auto" means v4 first, then v6.
func chooseAddr(list []netip.Addr, family string, current netip.Addr) (netip.Addr, bool) {
	var v4, v6 []netip.Addr
	seen := map[netip.Addr]bool{}
	for _, a := range list {
		a = a.Unmap().WithZone("")
		if seen[a] {
			continue
		}
		seen[a] = true
		if a.Is4() {
			v4 = append(v4, a)
		} else {
			v6 = append(v6, a)
		}
	}
	var filtered []netip.Addr
	switch family {
	case "v4":
		filtered = v4
	case "v6":
		filtered = v6
	default:
		filtered = append(v4, v6...)
	}
	for _, a := range filtered {
		if current.IsValid() && a == current {
			return a, true
		}
	}
	if len(filtered) > 0 {
		return filtered[0], true
	}
	return netip.Addr{}, false
}

func parseLiteral(host string) (netip.Addr, bool) {
	h := strings.TrimSuffix(strings.TrimPrefix(host, "["), "]")
	a, err := netip.ParseAddr(h)
	if err != nil {
		return netip.Addr{}, false
	}
	return a.Unmap().WithZone(""), true
}

// lookupAddrs gives all addresses of a host name.
func lookupAddrs(host string) ([]netip.Addr, error) {
	if a, ok := parseLiteral(host); ok {
		return []netip.Addr{a}, nil
	}
	if simulated && strings.HasSuffix(host, ".test") {
		return []netip.Addr{netip.MustParseAddr("192.0.2.7"), netip.MustParseAddr("2001:db8::7")}, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	list, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if err != nil {
		return nil, err
	}
	return list, nil
}

type resolveFunc func(host string) ([]netip.Addr, error)

// resolveHost finds the address for a target.
func resolveHost(fn resolveFunc, host, family string, current netip.Addr) (netip.Addr, error) {
	list, err := fn(host)
	if err != nil {
		return netip.Addr{}, err
	}
	a, ok := chooseAddr(list, family, current)
	if !ok {
		kind := ""
		switch family {
		case "v6":
			kind = "IPv6 "
		case "v4":
			kind = "IPv4 "
		}
		return netip.Addr{}, fmt.Errorf("no %saddress for %s", kind, host)
	}
	return a, nil
}
