package tunnel

import (
	"context"
	"net"
	"net/netip"
	"time"

	"github.com/miekg/dns"
)

// The OHOS build installs this hook on its private mihomo listener.
// Other platforms don't have Bowel's 172.19.0.1/30 interface.
var probeTunnel func(context.Context) bool

func probeTunDNS(ctx context.Context, serve func(context.Context, net.Conn, netip.AddrPort)) bool {
	ctx, cancel := context.WithTimeout(ctx, 350*time.Millisecond)
	defer cancel()
	client, server := net.Pipe()
	defer client.Close()
	go serve(ctx, server, netip.MustParseAddrPort("172.19.0.2:53"))
	query := new(dns.Msg).SetQuestion("httpdns.platform.dbankcloud.com.", dns.TypeA)
	reply, _, err := (&dns.Client{Net: "tcp"}).ExchangeWithConnContext(ctx, query, &dns.Conn{Conn: client})
	if err != nil || ctx.Err() != nil || !reply.Response || reply.Rcode != dns.RcodeSuccess ||
		len(reply.Question) != 1 || reply.Question[0] != query.Question[0] {
		return false
	}
	for _, answer := range reply.Answer {
		if a, ok := answer.(*dns.A); ok && a.A.IsGlobalUnicast() {
			return true
		}
	}
	return false
}
