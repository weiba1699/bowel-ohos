//go:build ohos_tun_probe

package tunnel

import (
	"context"

	"github.com/metacubex/mihomo/listener"
)

// The app itself is excluded from the OS VPN. Use the current listener's
// own DNS ingress. Never dial the same private address on the carrier.
func init() {
	probeTunnel = func(ctx context.Context) bool {
		l := listener.BowelTun()
		return l != nil && probeTunDNS(ctx, l.BowelDNS) && listener.BowelTun() == l
	}
}
