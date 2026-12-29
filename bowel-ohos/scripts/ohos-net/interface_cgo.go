//go:build ohos && cgo

// Project overlay for package net; built with GOOS=linux on OHOS.
package net

/*
#cgo LDFLAGS: -lnet_connection
#include <net/if.h>
#include <network/netmanager/net_connection.h>

// Keep the large SDK structures on the C heap, not the Go stack.
#include <stdlib.h>
*/
import "C"

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

func ohosReadInterfaces() ([]ohosInterfaceRecord, error) {
	nets := (*C.NetConn_NetHandleList)(C.calloc(1, C.size_t(C.sizeof_NetConn_NetHandleList)))
	prop := (*C.NetConn_ConnectionProperties)(C.calloc(1, C.size_t(C.sizeof_NetConn_ConnectionProperties)))
	if nets == nil || prop == nil {
		C.free(unsafe.Pointer(nets))
		C.free(unsafe.Pointer(prop))
		return nil, os.NewSyscallError("OH_NetConn", syscall.ENOMEM)
	}
	defer C.free(unsafe.Pointer(nets))
	defer C.free(unsafe.Pointer(prop))
	if code := C.OH_NetConn_GetAllNets(nets); code != 0 {
		return nil, fmt.Errorf("OH_NetConn_GetAllNets: code %d", code)
	}
	if nets.netHandleListSize < 0 || int(nets.netHandleListSize) > len(nets.netHandles) {
		return nil, fmt.Errorf("OH_NetConn_GetAllNets: invalid network count %d", nets.netHandleListSize)
	}

	// Loopback is not an OH_NetConn data network, but belongs in net.Interfaces.
	loopName := C.CString("lo")
	loopIndex := C.if_nametoindex(loopName)
	C.free(unsafe.Pointer(loopName))
	var records []ohosInterfaceRecord
	if loopIndex != 0 {
		records = append(records, ohosInterfaceRecord{
			iface: Interface{Index: int(loopIndex), Name: "lo", MTU: 65536, Flags: FlagUp | FlagRunning | FlagLoopback},
			addrs: []Addr{
				&IPNet{IP: IPv4(127, 0, 0, 1), Mask: CIDRMask(8, 32)},
				&IPNet{IP: ParseIP("::1"), Mask: CIDRMask(128, 128)},
			},
		})
	}
	for i := 0; i < int(nets.netHandleListSize); i++ {
		if code := C.OH_NetConn_GetConnectionProperties(&nets.netHandles[i], prop); code != 0 {
			// Do not report an incomplete set as success: in particular, omitting
			// the VPN's address would silently bypass the UDP loopback detector.
			return nil, fmt.Errorf("OH_NetConn_GetConnectionProperties(%d): code %d", nets.netHandles[i].netId, code)
		}
		name := C.GoString(&prop.ifaceName[0])
		if name == "" {
			return nil, fmt.Errorf("OH_NetConn_GetConnectionProperties(%d): empty interface", nets.netHandles[i].netId)
		}
		index, indexErr := C.if_nametoindex(&prop.ifaceName[0])
		if index == 0 {
			return nil, fmt.Errorf("if_nametoindex(%s): %v", name, indexErr)
		}
		if prop.netAddrListSize < 0 || int(prop.netAddrListSize) > len(prop.netAddrList) {
			return nil, fmt.Errorf("OH_NetConn_GetConnectionProperties(%s): invalid address count %d", name, prop.netAddrListSize)
		}
		flags := FlagUp | FlagRunning
		if name == "lo" {
			flags |= FlagLoopback
		}
		record := ohosInterfaceRecord{iface: Interface{
			Index: int(index), Name: name, MTU: int(prop.mtu), Flags: flags,
		}}
		for j := 0; j < int(prop.netAddrListSize); j++ {
			native := &prop.netAddrList[j]
			addr, err := ohosParseAddr(C.GoString(&native.address[0]), int(native.prefixlen))
			if err != nil {
				return nil, err
			}
			record.addrs = append(record.addrs, addr)
		}
		records = ohosAddInterface(records, record)
	}
	return records, nil
}

func ohosInterfaceTable(index int) ([]Interface, error) {
	records, err := ohosReadInterfaces()
	if err != nil {
		return nil, err
	}
	return ohosSelectInterfaces(records, index), nil
}

func ohosInterfaceAddrTable(iface *Interface) ([]Addr, error) {
	records, err := ohosReadInterfaces()
	if err != nil {
		return nil, err
	}
	return ohosSelectAddrs(records, iface), nil
}
