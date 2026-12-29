package locate

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/oboo/moho/internal/geo"
	"github.com/oboo/moho/internal/mihomo"
)

const sampleTrace = `fl=12f345
h=www.cloudflare.com
ip=203.0.113.7
ts=1762500000.123
visit_scheme=https
uag=Go-http-client/1.1
colo=NRT
sliver=none
http=http/1.1
loc=JP
tls=TLSv1.3
sni=plaintext
warp=off
gateway=off
rbi=off
kex=X25519
`

func TestParseTrace(t *testing.T) {
	ip, loc, colo := parseTrace(sampleTrace)
	if ip != "203.0.113.7" || loc != "JP" || colo != "NRT" {
		t.Fatalf("got %q %q %q", ip, loc, colo)
	}
	ip, loc, colo = parseTrace("ip=2001:db8::1\r\nloc=HK\r\ncolo=HKG\r\n")
	if ip != "2001:db8::1" || loc != "HK" || colo != "HKG" {
		t.Fatalf("CRLF: got %q %q %q", ip, loc, colo)
	}
	if ip, loc, colo = parseTrace("<html>nope</html>"); ip+loc+colo != "" {
		t.Fatalf("garbage: got %q %q %q", ip, loc, colo)
	}
}

func TestGuess(t *testing.T) {
	path := filepath.Join(t.TempDir(), "sub", "locate.json")
	now := time.Date(2026, 11, 7, 12, 0, 0, 0, time.UTC)
	hk, _ := geo.FromTrace("HK", "HKG")

	l := New(path)
	l.now = func() time.Time { return now }
	l.mu.Lock()
	l.cache["fresh"] = Result{Place: &hk, Source: SourceProbe, IP: "198.51.100.1", At: now.Add(-23 * time.Hour)}
	l.cache["stale"] = Result{Place: &hk, Source: SourceProbe, At: now.Add(-25 * time.Hour)}
	l.cache["noplace"] = Result{Source: SourceProbe, IP: "198.51.100.2", At: now}
	if err := l.saveLocked(); err != nil {
		t.Fatal(err)
	}
	l.mu.Unlock()

	// A new locator loads what the first one saved.
	l = New(path)
	l.now = func() time.Time { return now }

	if r := l.Guess("fresh", "🇯🇵 日本 01"); r.Source != SourceProbe || r.Place == nil || r.Place.Country != "HK" || r.IP != "198.51.100.1" {
		t.Errorf("fresh probe: %+v", r)
	}
	if r := l.Guess("stale", "🇯🇵 日本 01"); r.Source != SourceName || r.Place == nil || r.Place.Country != "JP" {
		t.Errorf("stale probe → name: %+v", r)
	}
	if r := l.Guess("noplace", "US Los Angeles"); r.Source != SourceName || r.Place == nil || r.Place.Country != "US" {
		t.Errorf("probe without place → name: %+v", r)
	}
	if r := l.Guess("other", "Relay-7 专线"); r.Source != SourceUnknown || r.Place != nil {
		t.Errorf("unknown: %+v", r)
	}
	if r := l.Guess("other", "新加坡 03"); r.Source != SourceName || r.Place.Country != "SG" {
		t.Errorf("name: %+v", r)
	}

	// A missing or broken cache file is an empty cache.
	_ = os.WriteFile(path, []byte("{"), 0o600)
	if r := New(path).Guess("fresh", ""); r.Source != SourceUnknown {
		t.Errorf("broken cache: %+v", r)
	}
	if r := New("").Guess("fresh", ""); r.Source != SourceUnknown {
		t.Errorf("no cache: %+v", r)
	}
}

func TestRecordKeepsTheDevicesPlace(t *testing.T) {
	l := New(filepath.Join(t.TempDir(), "locations.json"))
	if r := l.Guess("DIRECT", ""); r.Place != nil {
		t.Fatalf("known before any measurement: %+v", r)
	}
	if _, err := l.record("DIRECT", "ip=203.0.113.9\nloc=JP\ncolo=NRT\n"); err != nil {
		t.Fatal(err)
	}
	r := New(l.path).Guess("DIRECT", "")
	if r.Source != SourceProbe || r.Place == nil || r.Place.Country != "JP" {
		t.Fatalf("after a trace, from the file: %+v", r)
	}
	if _, err := l.record("x", "nothing useful"); err == nil {
		t.Fatal("a trace with no ip or loc was accepted")
	}
}

// A private selector that stalls once must redial. The independent trace
// may time out or have no usable place without disturbing the new channel.
func TestProbeSeparatesSelectorAndTraceRecovery(t *testing.T) {
	var selects, traces, dials atomic.Int32
	controller := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct{ Name string }
		if r.Method != http.MethodPut || r.URL.Path != "/proxies/"+ProbeGroup || json.NewDecoder(r.Body).Decode(&body) != nil || body.Name != "sample" {
			t.Errorf("unexpected selection %s %s %+v", r.Method, r.URL.Path, body)
		}
		if selects.Add(1) == 1 {
			w.WriteHeader(http.StatusOK)
			w.(http.Flusher).Flush() // stall while reading the PUT response body
			<-r.Context().Done()
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer controller.Close()
	c := mihomo.NewController(t.Context(), func(context.Context) (*mihomo.Client, error) {
		dials.Add(1)
		return mihomo.NewTCP(controller.Listener.Addr().String(), ""), nil
	})
	defer c.CloseIdleConnections()
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !r.URL.IsAbs() || r.Method != http.MethodGet {
			t.Errorf("trace bypassed proxy: %s %s", r.Method, r.URL)
		}
		switch traces.Add(1) {
		case 1:
			io.WriteString(w, sampleTrace)
		case 2:
			io.WriteString(w, "ip=192.0.2.1\nloc=XX\n")
		case 3:
			<-r.Context().Done()
		default:
			io.WriteString(w, "ip=192.0.2.2\nloc=HK\ncolo=HKG\n")
		}
	}))
	defer proxy.Close()
	l := New("")
	l.traceURL = proxy.URL + "/trace"
	probe := func() (Result, error) {
		return l.Probe(t.Context(), c, proxy.Listener.Addr().(*net.TCPAddr).Port, "sample")
	}
	start := time.Now()
	if got, err := probe(); err != nil || got.Place == nil || got.Place.Country != "JP" || selects.Load() != 2 || dials.Load() != 2 || traces.Load() != 1 {
		t.Fatalf("after selector retry: %+v, %v; selects=%d dials=%d traces=%d", got, err, selects.Load(), dials.Load(), traces.Load())
	}
	t.Logf("selector recovered after %v with %d dials", time.Since(start), dials.Load())
	if got, err := probe(); err != nil || got.Place != nil || got.IP != "192.0.2.1" {
		t.Fatalf("no location: %+v %v", got, err)
	}
	start = time.Now()
	if _, err := probe(); !errors.Is(err, context.DeadlineExceeded) || errors.Is(err, ErrSelectTimeout) || time.Since(start) > traceTimeout+time.Second {
		t.Fatalf("trace timeout: %v after %v", err, time.Since(start))
	}
	if got := l.Guess("sample", ""); got.Place == nil || got.Place.Country != "JP" || selects.Load() != 4 || dials.Load() != 2 || traces.Load() != 3 {
		t.Fatalf("miss invalidated good data or channel: %+v; selects=%d dials=%d traces=%d", got, selects.Load(), dials.Load(), traces.Load())
	}
	t.Logf("trace timed out after %v, dials still %d", time.Since(start), dials.Load())
	if got, err := probe(); err != nil || got.Place == nil || got.Place.Country != "HK" || dials.Load() != 2 {
		t.Fatalf("recovered trace: %+v, %v; dials=%d", got, err, dials.Load())
	}
}

func TestProbeRetiringSessionCancelsCONNECTAndQueue(t *testing.T) {
	controller := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer controller.Close()
	started, closed := make(chan struct{}), make(chan struct{})
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect {
			t.Errorf("unexpected trace method %s", r.Method)
		}
		close(started)
		select {
		case <-r.Context().Done():
			close(closed)
		case <-time.After(3 * time.Second):
			t.Error("abandoned CONNECT")
		}
	}))
	defer proxy.Close()
	l := New("")
	l.traceURL = "https://127.0.0.1/trace"
	session, retire := context.WithCancel(t.Context())
	defer retire()
	c := mihomo.NewTCP(controller.Listener.Addr().String(), "").WithSession(session)
	defer c.CloseIdleConnections()
	done := make(chan error, 2)
	probe := func() {
		_, err := l.Probe(t.Context(), c, proxy.Listener.Addr().(*net.TCPAddr).Port, "node")
		done <- err
	}
	go probe()
	select {
	case <-started:
	case <-time.After(2 * time.Second):
		t.Fatal("proxy was not reached")
	}
	go probe()
	retire()
	for range 2 {
		select {
		case err := <-done:
			if !errors.Is(err, context.Canceled) {
				t.Fatalf("retired probe: %v", err)
			}
		case <-time.After(time.Second):
			t.Fatal("probe did not leave on session retirement")
		}
	}
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("outstanding CONNECT survived session retirement")
	}
	if len(l.slot) != 0 || l.Guess("node", "").Source != SourceUnknown {
		t.Fatal("retired probe held slot or reported a location")
	}
}

func TestNetworkIsAddedButNotKept(t *testing.T) {
	path := filepath.Join(t.TempDir(), "locate.json")
	l := New(path)
	l.Network = func(ip string) (uint32, string, bool) {
		if ip != "203.0.113.7" {
			return 0, "", false
		}
		return 13335, "Cloudflare, Inc.", true
	}
	r, err := l.record("node-a", sampleTrace)
	if err != nil {
		t.Fatal(err)
	}
	if r.ASN != 13335 || r.Org != "Cloudflare, Inc." {
		t.Fatalf("record: %+v", r)
	}
	if g := l.Guess("node-a", "x"); g.ASN != 13335 || g.Org != "Cloudflare, Inc." {
		t.Fatalf("Guess: %+v", g)
	}
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(b, []byte("Cloudflare")) || bytes.Contains(b, []byte("13335")) {
		t.Fatalf("the cache file keeps the network: %s", b)
	}
	// Without the hook nothing is added.
	if g := New(path).Guess("node-a", "x"); g.ASN != 0 || g.Org != "" || g.IP != "203.0.113.7" {
		t.Fatalf("no hook: %+v", g)
	}
}
