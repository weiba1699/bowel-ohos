package net

import "testing"

func TestOHOSInterfaceAddresses(t *testing.T) {
	var records []ohosInterfaceRecord
	for _, item := range []struct {
		name, address string
		index, prefix int
	}{
		{"wlan0", "192.168.5.20", 7, 24},
		{"wlan0", "2001:db8::20", 7, 64},
		{"vpn-tun", "172.19.0.1", 15, 30},
		{"vpn-tun", "fdfe:dcba:9876::1", 15, 126},
	} {
		addr, err := ohosParseAddr(item.address, item.prefix)
		if err != nil {
			t.Fatal(err)
		}
		records = ohosAddInterface(records, ohosInterfaceRecord{
			iface: Interface{Index: item.index, Name: item.name, Flags: FlagUp | FlagRunning},
			addrs: []Addr{addr},
		})
	}
	if got := ohosSelectInterfaces(records, 0); len(got) != 2 {
		t.Fatalf("all interfaces: %v", got)
	}
	if got := ohosSelectInterfaces(records, 7); len(got) != 1 || got[0].Name != "wlan0" {
		t.Fatalf("interface by index: %v", got)
	}
	if got := ohosSelectInterfaces(records, 999); len(got) != 0 {
		t.Fatalf("missing interface matched: %v", got)
	}
	if got := ohosSelectAddrs(records, &Interface{Index: 7}); len(got) != 2 || got[0].String() != "192.168.5.20/24" || got[1].String() != "2001:db8::20/64" {
		t.Fatalf("physical addresses: %v", got)
	}
	if got := ohosSelectAddrs(records, &Interface{Index: 15}); len(got) != 2 || got[0].String() != "172.19.0.1/30" || got[1].String() != "fdfe:dcba:9876::1/126" {
		t.Fatalf("VPN addresses must be present for UDP loopback detection: %v", got)
	}
	if got := ohosSelectAddrs(records, nil); len(got) != 4 {
		t.Fatalf("all addresses: %v", got)
	}
}

func TestOHOSAddressValidation(t *testing.T) {
	for _, item := range []struct {
		address string
		prefix  int
	}{
		{"bad-address", 24}, {"192.168.5.20", 33}, {"::1", 129}, {"::1", -1},
	} {
		if _, err := ohosParseAddr(item.address, item.prefix); err == nil {
			t.Errorf("accepted invalid address/prefix: %+v", item)
		}
	}
	if addr, err := ohosParseAddr("fe80::1234%wlan0", 64); err != nil || addr.String() != "fe80::1234/64" {
		t.Fatalf("IPv6 scope: %v, %v", addr, err)
	}
}
