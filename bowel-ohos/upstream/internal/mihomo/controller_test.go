package mihomo

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestControllerRejectThenReplayOnce(t *testing.T) {
	for _, always := range []bool{false, true} {
		var calls, dials atomic.Int64
		s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			n := calls.Add(1)
			if r.Method != "PUT" || r.Header.Get("Authorization") != fmt.Sprintf("Bearer local-%d", n) {
				t.Error("wrong transport or method")
			}
			if n == 1 || always {
				w.WriteHeader(401)
				return
			}
			w.WriteHeader(204)
		}))
		c := NewController(t.Context(), func(context.Context) (*Client, error) {
			return NewTCP(s.Listener.Addr().String(), fmt.Sprintf("local-%d", dials.Add(1))), nil
		})
		err := c.Select(t.Context(), "main", "leaf")
		s.Close()
		if calls.Load() != 2 || dials.Load() != 2 || (always && !errors.Is(err, errUnauthorized)) || (!always && err != nil) {
			t.Fatalf("always=%v requests=%d dials=%d err=%v", always, calls.Load(), dials.Load(), err)
		}
	}
}

func TestControllerReadRetryAndAmbiguousWrite(t *testing.T) {
	for _, read := range []bool{true, false} {
		var calls, dials atomic.Int64
		s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if calls.Add(1) == 1 {
				w.Header().Set("Content-Length", "25")
				w.WriteHeader(200)
				w.(http.Flusher).Flush()
				<-r.Context().Done()
				return
			}
			fmt.Fprint(w, `{"uploadTotal":42,"connections":[]}`)
		}))
		c := NewController(t.Context(), func(context.Context) (*Client, error) {
			dials.Add(1)
			return NewTCP(s.Listener.Addr().String(), ""), nil
		})
		ctx, cancel := context.WithTimeout(t.Context(), 650*time.Millisecond)
		if read {
			v, err := c.Connections(ctx)
			if err != nil || v.UploadTotal != 42 || dials.Load() != 2 || calls.Load() != 2 {
				t.Errorf("GET result=%+v err=%v requests=%d", v, err, calls.Load())
			}
		} else if err := c.Select(ctx, "main", "leaf"); err == nil || calls.Load() != 1 || dials.Load() != 1 {
			t.Errorf("ambiguous PUT requests=%d err=%v", calls.Load(), err)
		}
		cancel()
		s.Close()
	}
}

func TestControllerWaitOneHandshakeAndCancel(t *testing.T) {
	var calls, dials atomic.Int64
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { calls.Add(1); w.WriteHeader(204) }))
	defer s.Close()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	begin, release := make(chan struct{}), make(chan struct{})
	c := NewController(ctx, func(ctx context.Context) (*Client, error) {
		if dials.Add(1) == 1 {
			close(begin)
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-release:
		}
		return NewTCP(s.Listener.Addr().String(), ""), nil
	})
	done := make(chan error, 16)
	for range 16 {
		go func() { done <- c.Select(t.Context(), "main", "leaf") }()
	}
	<-begin
	if calls.Load() != 0 {
		t.Fatal("command preceded handshake")
	}
	close(release)
	for range 16 {
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
	cancel()
	if err := c.Select(t.Context(), "main", "late"); !errors.Is(err, context.Canceled) || dials.Load() != 1 || calls.Load() != 16 {
		t.Fatalf("late=%v dials=%d calls=%d", err, dials.Load(), calls.Load())
	}
}

func TestControllerExpiredTransportCannotEvictReplacement(t *testing.T) {
	var n atomic.Int64
	c := NewController(t.Context(), func(context.Context) (*Client, error) { n.Add(1); return NewUnix("unused"), nil })
	first, _ := c.transport(t.Context())
	c.drop(first)
	next, _ := c.transport(t.Context())
	c.drop(first)
	got, err := c.transport(t.Context())
	if err != nil || got != next || n.Load() != 2 {
		t.Fatalf("stale request evicted active client, dials=%d", n.Load())
	}
}
