package mihomo

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"sync/atomic"
	"time"
)

// Only the OHOS UI uses a dual transport. Every published transport has
// completed a handshake. Commands wait on one dial, bounded by their context.
type controller struct {
	active  atomic.Pointer[Client]
	dialing chan struct{}
	dial    func(context.Context) (*Client, error)
}

func NewController(session context.Context, dial func(context.Context) (*Client, error)) *Client {
	return &Client{session: session, link: &controller{dialing: make(chan struct{}, 1), dial: dial}}
}

func (c *Client) Ready(ctx context.Context) error {
	ctx, cancel := c.RequestContext(ctx)
	defer cancel()
	_, err := c.transport(ctx)
	return err
}

func (c *Client) transport(ctx context.Context) (*Client, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if c.link == nil {
		return c, nil
	}
	if live := c.link.active.Load(); live != nil {
		return live, nil
	}
	select {
	case c.link.dialing <- struct{}{}:
		defer func() { <-c.link.dialing }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if live := c.link.active.Load(); live != nil {
		return live, nil
	}
	live, err := c.link.dial(ctx)
	if err != nil {
		return nil, err
	}
	if ctx.Err() != nil || c.session.Err() != nil {
		live.CloseIdleConnections()
		return nil, context.Canceled
	}
	c.link.active.Store(live)
	return live, nil
}

func (c *Client) drop(live *Client) {
	if live != nil && c.link != nil && c.link.active.CompareAndSwap(live, nil) {
		live.CloseIdleConnections()
	}
}

func (c *Client) CloseIdleConnections() {
	if c.link != nil {
		c.drop(c.link.active.Load())
		return
	}
	c.http.CloseIdleConnections()
}

var errUnauthorized = errors.New("mihomo: Unauthorized")

func connectionLost(err error) bool {
	var ne net.Error
	return errors.Is(err, context.DeadlineExceeded) || errors.As(err, &ne) || errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF)
}

func (c *Client) do(ctx context.Context, method, path string, body, out any) error {
	ctx, cancel := c.RequestContext(ctx)
	defer cancel()
	if c.link == nil {
		return c.request(ctx, method, path, body, out)
	}
	read := method == http.MethodGet && (path == "/connections" || path == "/proxies" || path == "/providers/proxies" || path == "/version" || path == "/configs")
	if read {
		var end context.CancelFunc
		ctx, end = context.WithTimeout(ctx, 3*time.Second)
		defer end()
	}
	var err error
	for attempt := 0; attempt < 2; attempt++ {
		call := ctx
		end := func() {}
		if read && attempt == 0 {
			deadline, _ := ctx.Deadline()
			call, end = context.WithTimeout(ctx, time.Until(deadline)/2)
		}
		var live *Client
		live, err = c.transport(call)
		if err == nil {
			err = live.request(call, method, path, body, out)
		}
		end()
		if err == nil {
			return nil
		}
		unauthorized := errors.Is(err, errUnauthorized)
		if !unauthorized && !connectionLost(err) {
			return err
		}
		c.drop(live)
		// 401 was rejected before dispatch. Never replay a write with an
		// ambiguous outcome, including a PUT that timed out after commit.
		if ctx.Err() != nil || (!read && !unauthorized) {
			return err
		}
	}
	return err
}
