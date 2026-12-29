package health

import (
	"context"
	"errors"
	"fmt"
	"net"
	"slices"
	"testing"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/hub/executor"
	D "github.com/miekg/dns"
)

func saveBinding(t *testing.T) {
	t.Helper()
	old, device, r := physical.Load(), dialer.DefaultInterface.Load(), resolver.DefaultResolver
	t.Cleanup(func() {
		physical.Store(old)
		dialer.DefaultInterface.Store(device)
		resolver.DefaultResolver = r
	})
}

type testAnswers struct {
	resolver.Resolver
	last byte
}

func (a testAnswers) ExchangeContext(_ context.Context, q *D.Msg) (*D.Msg, error) {
	m := new(D.Msg).SetReply(q)
	m.Answer = []D.RR{&D.A{Hdr: D.RR_Header{Name: q.Question[0].Name, Class: D.ClassINET, Rrtype: D.TypeA, Ttl: 120}, A: net.IPv4(192, 0, 2, a.last)}}
	return m, nil
}

type cacheCounters struct {
	resolver.Resolver
	cleared, reset int
}

func (r *cacheCounters) ClearCache()      { r.cleared++ }
func (r *cacheCounters) ResetConnection() { r.reset++ }

func TestNetworkBindingAndL1(t *testing.T) {
	saveBinding(t)
	counts := new(cacheCounters)
	resolver.DefaultResolver = counts
	servers := []string{"192.0.2.8", "192.0.2.8:53", "[2001:db8::2]:53"}
	if err := bindNetwork("wlan0", servers); err != nil {
		t.Fatal(err)
	}
	first := physical.Load()
	servers[0] = "192.0.2.10"
	want := []string{"192.0.2.8:53", "[2001:db8::2]:53"}
	if dialer.DefaultInterface.Load() != "wlan0" || !slices.Equal(first.servers, want) {
		t.Fatalf("incorrect physical binding: %+v", first)
	}
	if err := bindNetwork("wlan0", want); err != nil || physical.Load() != first || counts.cleared != 1 {
		t.Fatal("same notification replaced the resolver or flushed the cache")
	}
	if err := refreshBinding("wlan0", want); err != nil || physical.Load() == first || counts.cleared != 2 {
		t.Fatal("L1 did not refresh a stale same-network binding")
	}
	if err := bindNetwork("rmnet0", nil); err != nil {
		t.Fatal(err)
	}
	fallback := physical.Load()
	if dialer.DefaultInterface.Load() != "rmnet0" || len(fallback.servers) == 0 || !slices.Equal(fallback.servers, bootstrap) || !fallback.r.Invalid() {
		t.Fatal("empty DNS list retained the previous carrier or left no usable server")
	}
	if err := bindNetwork("rmnet0", []string{}); err != nil || physical.Load() != fallback || counts.cleared != 3 || counts.reset != 0 || resolver.DefaultResolver != counts {
		t.Fatal("unnecessary cache flush or connection reset")
	}
}

func TestNetworkBindingInvalidInput(t *testing.T) {
	saveBinding(t)
	dialer.DefaultInterface.Store("wlan0")
	old := physical.Load()
	for _, device := range []string{"", "lo", "Tun0", "vpn-tun", "bad name", "wlan0\x00"} {
		if bindNetwork(device, nil) == nil {
			t.Errorf("accepted device %q", device)
		}
	}
	for _, addr := range []string{"not-an-ip", "[::1]:53", "127.0.0.1:53", "192.0.2.1:5353", "0.0.0.0", "172.19.0.2:53"} {
		if bindNetwork("rmnet0", []string{"192.0.2.1:53", addr}) == nil {
			t.Errorf("accepted invalid server %q", addr)
		}
	}
	if physical.Load() != old || dialer.DefaultInterface.Load() != "wlan0" {
		t.Fatal("invalid update partially committed")
	}
	dialer.DefaultInterface.Store("")
	physical.Store(&dnsBinding{servers: bootstrap}) // nil transport must never be called
	q := new(D.Msg).SetQuestion("fixture.example.", D.TypeA)
	if _, err := (carrierDNS{}).ExchangeContext(t.Context(), q); !errors.Is(err, errNoInterface) {
		t.Fatalf("unbound DNS exchange: %v", err)
	}
}

type oldAnswer struct {
	testAnswers
	started, release chan struct{}
}

func (a oldAnswer) ExchangeContext(ctx context.Context, q *D.Msg) (*D.Msg, error) {
	close(a.started)
	<-a.release
	return a.testAnswers.ExchangeContext(ctx, q)
}

func TestPhysicalDNSLateAnswer(t *testing.T) {
	saveBinding(t)
	dialer.DefaultInterface.Store("wlan0")
	a := oldAnswer{started: make(chan struct{}), release: make(chan struct{})}
	physical.Store(&dnsBinding{device: "wlan0", r: a})
	done := make(chan error, 1)
	go func() {
		q := new(D.Msg).SetQuestion("fixture.example.", D.TypeA)
		_, err := (carrierDNS{}).ExchangeContext(t.Context(), q)
		done <- err
	}()
	<-a.started
	err := bindNetwork("rmnet0", nil)
	close(a.release)
	if late := <-done; err != nil || late == nil {
		t.Fatalf("rebind = %v, stale result = %v", err, late)
	}
}

func TestPhysicalDNSConfig(t *testing.T) {
	saveBinding(t)
	cfg, err := executor.ParseWithBytes([]byte(fmt.Sprintf(`
interface-name: wlan0
rules: ["MATCH,DIRECT"]
dns:
  enable: true
  default-nameserver: [192.0.2.1]
  nameserver: [%[1]s]
  nameserver-policy:
    "fixture.example": [%[1]s]
  direct-nameserver: [%[1]s]
  proxy-server-nameserver: [%[1]s]
`, PhysicalDNS)))
	if err != nil {
		t.Fatal(err)
	}
	d := cfg.DNS
	if len(d.NameServerPolicy) != 1 || d.NameServerPolicy[0].NameServers[0].Addr != physicalDNSName {
		t.Fatal("missing carrier policy")
	}
	r := dns.NewResolver(dns.Config{Main: d.NameServer, Policy: d.NameServerPolicy, DirectServer: d.DirectNameServer, ProxyServer: d.ProxyServerNameserver})
	resolver.DefaultResolver = r
	// Keep the same config, registered client and all three outer caches alive.
	// Only the innermost DNS exchange is synthetic, so no packet can leave.
	for _, last := range []byte{1, 2} {
		if err := bindNetwork("wlan0", []string{fmt.Sprintf("192.0.2.%d:53", last)}); err != nil {
			t.Fatal(err)
		}
		b := *physical.Load()
		b.r = testAnswers{last: last}
		physical.Store(&b)
		for _, outer := range []*dns.Resolver{r.Resolver, r.DirectResolver, r.ProxyResolver} {
			ips, err := outer.LookupIPv4(t.Context(), "fixture.example")
			if err != nil || len(ips) != 1 || ips[0].As4()[3] != last {
				t.Fatalf("carrier %d: got %v, %v", last, ips, err)
			}
		}
	}
}
