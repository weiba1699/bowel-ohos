package bridge

import (
	"context"
	"os"
	"path/filepath"
	"time"

	"github.com/oboo/moho/internal/mihomo"
	"github.com/oboo/moho/mobile/bridge/internal/localapi"
)

// Waiters capture one startup. Closing it with a nil client cancels all of
// them, even if a different VPN has already started when they wake up.
type startup struct {
	done   chan struct{}
	client *mihomo.Client
}

func (x *bridge) awaitController(parent context.Context) (*mihomo.Client, error) {
	ctx, cancel := context.WithTimeout(parent, 12*time.Second)
	defer cancel()
	x.mu.Lock()
	pending, c := x.pending, x.client
	x.mu.Unlock()
	if pending != nil {
		select {
		case <-pending.done:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
		c = pending.client
		if c == nil {
			return nil, context.Canceled
		}
	}
	if c != nil {
		return c, c.Ready(ctx)
	}
	return nil, nil // offline settings remain editable
}

func (x *bridge) controlClient(session context.Context) *mihomo.Client {
	return mihomo.NewController(session, func(ctx context.Context) (*mihomo.Client, error) {
		return dialController(ctx, x.dir, localapi.Address)
	})
}

// Nothing reaches an unverified transport. The private socket is preferred,
// and TCP uses the current installation key, including after a 401.
func dialController(parent context.Context, dir, address string) (*mihomo.Client, error) {
	ctx, cancel := context.WithTimeout(parent, 3*time.Second)
	defer cancel()
	for {
		for _, channel := range []string{"unix", "tcp"} {
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			var c *mihomo.Client
			if channel == "unix" {
				c = mihomo.NewUnix(filepath.Join(dir, socketName))
			} else {
				key, err := localapi.Secret(dir)
				if err != nil {
					continue
				}
				c = mihomo.NewTCP(address, key)
			}
			call, end := context.WithTimeout(ctx, 450*time.Millisecond)
			v, err := c.Version(call)
			end()
			if err == nil && v.Version != "" && ctx.Err() == nil {
				_ = os.WriteFile(filepath.Join(dir, "control.txt"), []byte(channel+"\n"), 0600)
				return c, nil
			}
			c.CloseIdleConnections()
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(120 * time.Millisecond):
		}
	}
}
