package tunnel

import (
	"context"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/miekg/dns"
)

func TestTunnelPrivateDNS(t *testing.T) {
	for _, mode := range []string{"ready", "silent", "wrong-name", "no-address", "closed"} {
		t.Run(mode, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 150*time.Millisecond)
			defer cancel()
			ok := probeTunDNS(ctx, func(ctx context.Context, conn net.Conn, dst netip.AddrPort) {
				defer conn.Close()
				if dst.String() != "172.19.0.2:53" {
					t.Errorf("unexpected VPN destination %s", dst)
					return
				}
				if mode == "closed" {
					return
				}
				wire := dns.Conn{Conn: conn}
				q, err := wire.ReadMsg()
				if err != nil || len(q.Question) != 1 || q.Question[0].Name != "httpdns.platform.dbankcloud.com." {
					t.Error("missing resolver question")
					return
				}
				if mode == "silent" {
					<-ctx.Done()
					return
				}
				r := new(dns.Msg).SetReply(q)
				if mode == "wrong-name" {
					r.Question[0].Name = "other.test."
				}
				if mode != "no-address" {
					r.Answer = []dns.RR{&dns.A{Hdr: dns.RR_Header{Name: r.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET}, A: net.IPv4(198, 18, 0, 9)}}
				}
				_ = wire.WriteMsg(r)
			})
			if ok != (mode == "ready") {
				t.Fatalf("private TUN DNS success=%t", ok)
			}
		})
	}
}
