package health

import (
	"context"
	"errors"
	"net/netip"
	"slices"
	"strings"
	"sync/atomic"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/iface"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/dns"
	D "github.com/miekg/dns"
)

const physicalDNSName = "bowel-physical-dns"

// PhysicalDNS goes in the config's carrier nameserver and policy slots. The
// v1.19.33 named DNS registry dispatches each query to the registered client.
// No overlay connection, proxy provider or additional listener is involved.
const PhysicalDNS = "easytier://" + physicalDNSName

type carrierDNS struct{}

type dnsBinding struct {
	device  string
	servers []string
	r       resolver.Resolver
}

var (
	bootstrap      = []string{"223.5.5.5:53", "119.29.29.29:53"}
	physical       atomic.Pointer[dnsBinding]
	errNoInterface = errors.New("physical DNS requires a physical interface")
)

func init() {
	physical.Store(newBinding("", bootstrap))
	dns.RegisterEasyTierDnsClient(physicalDNSName, carrierDNS{})
}

func newBinding(device string, servers []string) *dnsBinding {
	ns := make([]dns.NameServer, len(servers))
	for i, s := range servers {
		ns[i].Addr = s
	}
	r := dns.NewResolver(dns.Config{Main: ns, IPv6: true})
	return &dnsBinding{device: device, servers: servers, r: r.Resolver}
}

func (carrierDNS) Address() string  { return PhysicalDNS }
func (carrierDNS) ResetConnection() {} // UDP queries have no pooled connections.

func (carrierDNS) ExchangeContext(ctx context.Context, q *D.Msg) (*D.Msg, error) {
	b := physical.Load()
	device := dialer.DefaultInterface.Load()
	if !physicalDevice(device) || b.device != "" && b.device != device {
		return nil, errNoInterface
	}
	msg, err := b.r.ExchangeContext(ctx, q)
	if physical.Load() != b || dialer.DefaultInterface.Load() != device {
		return nil, errors.New("physical DNS changed during lookup")
	}
	return msg, err
}

func physicalDevice(device string) bool {
	name := strings.ToLower(device)
	return name != "" && len(name) <= 15 && name != "lo" && !strings.HasPrefix(name, "tun") &&
		!strings.Contains(name, "vpn") && !strings.ContainsAny(name, " \t\r\n/\x00")
}

// bindNetwork runs under the engine gate. Keep the resolver captured by the
// TUN service, its split policies, user-selected DoH and fake-IP maps intact.
func bindNetwork(device string, servers []string) error {
	return updateBinding(device, servers, false)
}

// L1 also repairs a stale binding when the carrier reused its device and DNS.
func refreshBinding(device string, servers []string) error {
	return updateBinding(device, servers, true)
}

func updateBinding(device string, servers []string, refresh bool) error {
	if !physicalDevice(device) {
		return errNoInterface
	}
	var addresses []string
	for _, server := range servers {
		ap, err := netip.ParseAddrPort(server)
		if err != nil {
			ip, err := netip.ParseAddr(server)
			if err != nil {
				return errors.New("invalid physical DNS address")
			}
			ap = netip.AddrPortFrom(ip, 53)
		}
		ip := ap.Addr().Unmap()
		if ap.Port() != 53 || !ip.IsGlobalUnicast() || ip.Zone() != "" || ip.String() == "172.19.0.2" {
			return errors.New("invalid physical DNS server")
		}
		s := netip.AddrPortFrom(ip, 53).String()
		if !slices.Contains(addresses, s) {
			addresses = append(addresses, s)
		}
	}
	if len(addresses) == 0 {
		addresses = bootstrap
	}
	current := physical.Load()
	moved := dialer.DefaultInterface.Load() != device
	if !refresh && !moved && current.device == device && slices.Equal(current.servers, addresses) {
		return nil
	}
	next := newBinding(device, addresses)
	if moved || refresh {
		iface.FlushCache()
	}
	if moved {
		dialer.DefaultInterface.Store(device)
	}
	physical.Store(next)
	if refresh {
		dns.RegisterEasyTierDnsClient(physicalDNSName, carrierDNS{})
	}
	// dns.Resolvers.ClearCache includes main, direct and proxy resolution.
	if r := resolver.DefaultResolver; r != nil {
		r.ClearCache()
	}
	return nil
}
