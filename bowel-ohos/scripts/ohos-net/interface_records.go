// Project overlay for package net; consumed only by scripts/ohos_build.py.
package net

import (
	"fmt"
	"net/netip"
)

type ohosInterfaceRecord struct {
	iface Interface
	addrs []Addr
}

func ohosAddInterface(records []ohosInterfaceRecord, record ohosInterfaceRecord) []ohosInterfaceRecord {
	for i := range records {
		if records[i].iface.Index == record.iface.Index && records[i].iface.Name == record.iface.Name {
			records[i].addrs = append(records[i].addrs, record.addrs...)
			return records
		}
	}
	return append(records, record)
}

func ohosSelectInterfaces(records []ohosInterfaceRecord, index int) []Interface {
	var result []Interface
	for _, record := range records {
		if index == 0 || record.iface.Index == index {
			result = append(result, record.iface)
		}
	}
	return result
}

func ohosSelectAddrs(records []ohosInterfaceRecord, iface *Interface) []Addr {
	var result []Addr
	for _, record := range records {
		if iface == nil || record.iface.Index == iface.Index {
			result = append(result, record.addrs...)
		}
	}
	return result
}

func ohosParseAddr(address string, prefixlen int) (Addr, error) {
	ip, err := netip.ParseAddr(address)
	if err != nil {
		return nil, fmt.Errorf("OH_NetConn address %q: %w", address, err)
	}
	// The C API supplies IPv4 and IPv6 as text and the prefix separately.
	// Strip a scope before converting to IPNet; its interface carries the zone.
	ip = ip.WithZone("")
	bits := ip.BitLen()
	if prefixlen < 0 || prefixlen > bits {
		return nil, fmt.Errorf("OH_NetConn invalid prefix %d for %s", prefixlen, address)
	}
	return &IPNet{IP: IP(ip.AsSlice()), Mask: CIDRMask(prefixlen, bits)}, nil
}
