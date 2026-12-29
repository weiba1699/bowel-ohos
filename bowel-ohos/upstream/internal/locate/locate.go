// Package locate finds where a node really exits: from a probe through the
// node (Cloudflare's /cdn-cgi/trace) when there is one, else from the node's
// name.
package locate

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/oboo/moho/internal/geo"
	"github.com/oboo/moho/internal/mihomo"
)

// ProbeGroup is the selector the probe listener is bound to (core.ProbeGroup;
// repeated here so locate does not depend on core).
const ProbeGroup = "MOHO-PROBE"

// Direct is the node that measures the user's own location.
const Direct = "DIRECT"

// Sources of a Result.
const (
	SourceProbe   = "probe"
	SourceName    = "name"
	SourceUnknown = "unknown"
)

const (
	traceURL      = "https://www.cloudflare.com/cdn-cgi/trace"
	selectTimeout = time.Second
	traceTimeout  = 2500 * time.Millisecond
	// maxAge is how long a probe is trusted by Guess.
	maxAge = 24 * time.Hour
)

// ErrSelectTimeout means the controller never confirmed the probe target.
// A slow trace through a selected node does not indicate a controller failure.
var ErrSelectTimeout = errors.New("probe selector timed out")

// Result is where a node exits, and how Moho knows.
type Result struct {
	Place  *geo.Place `json:"place,omitempty"`
	Source string     `json:"source"` // "probe", "name", "unknown"
	IP     string     `json:"ip,omitempty"`
	// ASN and Org are the network IP belongs to (13335, "Cloudflare, Inc."),
	// when Network knows it. They are looked up as a result is read, not
	// kept in the cache file.
	ASN uint32    `json:"-"`
	Org string    `json:"-"`
	At  time.Time `json:"at"`
}

// Locator caches probes by node and keeps them in a JSON file.
type Locator struct {
	path     string
	traceURL string
	now      func() time.Time
	slot     chan struct{} // one probe at a time
	mu       sync.Mutex
	cache    map[string]Result
	// named is geo.FromName by display name: a snapshot asks for every
	// node's, every 2 s, and names don't move.
	named map[string]namedPlace
	// Login, when set, gives the probe listener's user and password.
	Login func() *url.Userinfo
	// Network, when set, gives an exit IP's autonomous system and its
	// organization without waiting on the network; ok is false when that
	// isn't known.
	Network func(ip string) (asn uint32, org string, ok bool)
}

type namedPlace struct {
	place geo.Place
	ok    bool
}

// New returns a locator whose probes are kept in cachePath (none if empty),
// loading the ones already there.
func New(cachePath string) *Locator {
	l := &Locator{path: cachePath, traceURL: traceURL, now: time.Now, slot: make(chan struct{}, 1), cache: map[string]Result{}}
	if cachePath != "" {
		if b, err := os.ReadFile(cachePath); err == nil {
			_ = json.Unmarshal(b, &l.cache)
		}
		if l.cache == nil {
			l.cache = map[string]Result{}
		}
	}
	return l
}

// Guess answers without the network: a cached probe (at most 24 h old), else
// geo.FromName(display), else unknown.
func (l *Locator) Guess(node, display string) Result {
	now := l.now()
	l.mu.Lock()
	r, ok := l.cache[node]
	l.mu.Unlock()
	if ok && r.Place != nil && now.Sub(r.At) <= maxAge {
		return l.network(r)
	}
	l.mu.Lock()
	n, seen := l.named[display]
	l.mu.Unlock()
	if !seen {
		n.place, n.ok = geo.FromName(display)
		l.mu.Lock()
		if l.named == nil || len(l.named) >= 4096 { // names that come and go
			l.named = map[string]namedPlace{}
		}
		l.named[display] = n
		l.mu.Unlock()
	}
	if n.ok {
		p := n.place
		return Result{Place: &p, Source: SourceName, At: now}
	}
	return Result{Source: SourceUnknown, At: now}
}

// Probe measures where node exits; node "DIRECT" measures the user's own
// location. It points the selector group MOHO-PROBE at node, then requests
// Cloudflare's trace through the probe listener 127.0.0.1:probePort and maps
// its loc and colo with geo.FromTrace. Probes run one at a time; results are
// cached by node and written to the cache file.
func (l *Locator) Probe(ctx context.Context, c *mihomo.Client, probePort int, node string) (Result, error) {
	// Select uses the controller, but the trace opens its own socket. Both
	// must stop on disconnect, including a probe still waiting for the slot.
	ctx, cancel := c.RequestContext(ctx)
	defer cancel()
	var result Result
	err := l.Through(ctx, c, probePort, node, func(proxy *url.URL) error {
		var err error
		result, err = l.trace(ctx, node, proxy)
		return err
	})
	if result.Source == "" {
		result = Result{Source: SourceUnknown, At: l.now()}
	}
	return result, err
}

// Through points the selector group MOHO-PROBE at node and runs fn, which
// may send what it likes through the probe listener 127.0.0.1:probePort
// (proxy has its address, with the listener's login): it leaves by node.
// The location probes and fn take turns, so the group stays on node until
// fn returns. fn should open connections of its own: a kept-alive one
// still goes through the node it was opened on.
func (l *Locator) Through(ctx context.Context, c *mihomo.Client, probePort int, node string, fn func(proxy *url.URL) error) error {
	select {
	case l.slot <- struct{}{}:
	case <-ctx.Done():
		return ctx.Err()
	}
	defer func() { <-l.slot }()
	if err := selectProbe(ctx, c, node); err != nil {
		return fmt.Errorf("select %s: %w", node, err)
	}
	var login *url.Userinfo
	if l.Login != nil {
		login = l.Login()
	}
	return fn(&url.URL{Scheme: "http", User: login, Host: "127.0.0.1:" + strconv.Itoa(probePort)})
}

// The selector is private and the slot is held, so repeating the same PUT
// once after a timeout is safe. The controller drops the failed transport.
func selectProbe(ctx context.Context, c *mihomo.Client, node string) error {
	var err error
	for range 2 {
		call, cancel := context.WithTimeout(ctx, selectTimeout)
		err = c.Select(call, ProbeGroup, node)
		if cause := call.Err(); cause != nil {
			err = cause
		}
		cancel()
		if ctx.Err() != nil {
			return ctx.Err()
		}
		var ne net.Error
		if !errors.As(err, &ne) || !ne.Timeout() {
			return err
		}
	}
	return fmt.Errorf("%w: %w", ErrSelectTimeout, err)
}

// Direct measures where this device is by requesting the trace itself, for
// when no core is running to send it through. It is only right when nothing
// tunnels the device's own traffic: under a VPN it would find the VPN's exit.
// The result is cached as Probe("DIRECT") would be.
func (l *Locator) Direct(ctx context.Context) (Result, error) {
	select {
	case l.slot <- struct{}{}:
	case <-ctx.Done():
		return Result{Source: SourceUnknown, At: l.now()}, ctx.Err()
	}
	defer func() { <-l.slot }()
	return l.trace(ctx, Direct, nil)
}

func (l *Locator) trace(ctx context.Context, node string, proxy *url.URL) (Result, error) {
	body, err := fetchTrace(ctx, proxy, l.traceURL)
	if err == nil {
		err = ctx.Err()
	}
	if err != nil {
		return Result{Source: SourceUnknown, At: l.now()}, err
	}
	return l.record(node, body)
}

// record reads a trace answer and caches what it says about node.
func (l *Locator) record(node, body string) (Result, error) {
	ip, loc, colo := parseTrace(body)
	if ip == "" && loc == "" {
		return Result{Source: SourceUnknown, At: l.now()}, errors.New("trace: no ip or loc in the answer")
	}
	r := Result{Source: SourceProbe, IP: ip, At: l.now()}
	p, ok := geo.FromTrace(loc, colo)
	if !ok {
		// An IP without a known place must not erase a usable measurement.
		return l.network(r), nil
	}
	r.Place = &p
	l.mu.Lock()
	l.cache[node] = r
	l.mu.Unlock()
	err := l.saveLocked()
	return l.network(r), err
}

// network adds what Network knows about r's IP.
func (l *Locator) network(r Result) Result {
	if l.Network == nil || r.IP == "" {
		return r
	}
	if n, org, ok := l.Network(r.IP); ok {
		r.ASN, r.Org = n, org
	}
	return r
}

// fetchTrace uses one fresh connection per trace. A nil proxy means DIRECT
// with the tunnel off. CloseIdleConnections also cancels a pending CONNECT
// or TLS handshake left behind when the request times out.
func fetchTrace(ctx context.Context, proxy *url.URL, target string) (string, error) {
	tr := &http.Transport{DisableKeepAlives: true, Proxy: http.ProxyURL(proxy)}
	defer tr.CloseIdleConnections()
	client := &http.Client{Timeout: traceTimeout, Transport: tr}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return "", err
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("trace: %w", err)
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil {
		return "", fmt.Errorf("trace: %w", err)
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("trace: %s", resp.Status)
	}
	return string(b), nil
}

// parseTrace reads the key=value lines of a /cdn-cgi/trace answer.
func parseTrace(body string) (ip, loc, colo string) {
	for _, line := range strings.Split(body, "\n") {
		k, v, ok := strings.Cut(strings.TrimSpace(line), "=")
		if !ok {
			continue
		}
		switch k {
		case "ip":
			ip = v
		case "loc":
			loc = v
		case "colo":
			colo = v
		}
	}
	return ip, loc, colo
}

// The probe slot serializes writers through record and saveLocked. Guess
// only reads this map, so disk I/O need not hold the readers' mutex.
func (l *Locator) saveLocked() error {
	if l.path == "" {
		return nil
	}
	b, err := json.MarshalIndent(l.cache, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(l.path), 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(l.path), ".locate-*")
	if err != nil {
		return err
	}
	_, err = tmp.Write(b)
	if cerr := tmp.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = os.Rename(tmp.Name(), l.path)
	}
	if err != nil {
		_ = os.Remove(tmp.Name())
	}
	return err
}
