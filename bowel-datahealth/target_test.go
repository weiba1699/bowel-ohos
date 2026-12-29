package health

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	out "github.com/metacubex/mihomo/adapter/outbound"
	C "github.com/metacubex/mihomo/constant"
)

// Only the test leaf can reach this TLS listener. Its address never appears
// in target, so a direct dial of the requested address cannot pass the test.
type testLeaf struct {
	C.Proxy
	endpoint string
	domain   bool
	down     atomic.Bool
	silent   atomic.Bool
	calls    atomic.Int64
}

func (p *testLeaf) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	p.calls.Add(1)
	if p.silent.Load() {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	addressOK := m.DstIP.String() == "10.23.45.67" && m.Host == ""
	if p.domain {
		addressOK = !m.DstIP.IsValid() && m.Host == "www.gstatic.com"
	}
	if p.down.Load() || !addressOK || m.DstPort != 443 || m.NetWork != C.TCP || m.Type != C.TUN {
		return nil, errors.New("unreachable")
	}
	c, err := (&net.Dialer{}).DialContext(ctx, "tcp", p.endpoint)
	if err != nil {
		return nil, err
	}
	return out.NewConn(c, p.Adapter()), nil
}
func tlsFixture(t *testing.T) (target, *testLeaf) {
	t.Helper()
	return tlsFixtureForName(t, "example.com")
}

func automaticTLSFixture(t *testing.T) (target, *testLeaf) {
	t.Helper()
	tg, p := tlsFixtureForName(t, "www.gstatic.com")
	p.domain = true
	return target{roots: tg.roots}, p
}

func tlsFixtureForName(t *testing.T, name string) (target, *testLeaf) {
	t.Helper()
	s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != name || r.TLS.ServerName != name || r.Method != "GET" {
			w.WriteHeader(400)
			return
		}
		switch r.URL.Path {
		case "/generate_204":
			w.WriteHeader(204)
		case "/hang":
			<-r.Context().Done()
		case "/redirect":
			http.Redirect(w, r, "/generate_204", 302)
		default:
			w.WriteHeader(200)
		}
	}))
	s.Config.ErrorLog = log.New(io.Discard, "", 0)
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	cert := &x509.Certificate{SerialNumber: big.NewInt(1), DNSNames: []string{name},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, cert, cert, pub, key)
	if err != nil {
		t.Fatal(err)
	}
	s.TLS = &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}
	s.StartTLS()
	t.Cleanup(s.Close)
	roots := x509.NewCertPool()
	roots.AddCert(s.Certificate())
	return target{Address: netip.MustParseAddrPort("10.23.45.67:443"), Name: name, Path: "/generate_204", roots: roots}, &testLeaf{Proxy: fixtureLeaf("a", "p"), endpoint: s.Listener.Addr().String()}
}

func TestAutomaticTargetUsesLeafDomainMetadata(t *testing.T) {
	tg, p := automaticTLSFixture(t)
	ctx, cancel := context.WithTimeout(t.Context(), probeLimit)
	defer cancel()
	if !tg.probe(ctx, p) || p.calls.Load() != 1 {
		t.Fatal("automatic HTTPS 204 did not use leaf domain metadata")
	}
	p.down.Store(true)
	if tg.probe(ctx, p) || p.calls.Load() != 2 {
		t.Fatal("automatic target bypassed the blocked leaf")
	}
	for _, other := range []C.Proxy{fixtureGroup(t, C.Selector, "main", p), fixtureLeaf("DIRECT", ""), fixtureLeaf("REJECT", ""), fixtureLeaf("MOHO-PROBE", "")} {
		if tg.probe(ctx, other) {
			t.Fatalf("automatic target accepted %s", other.Name())
		}
	}
	if p.calls.Load() != 2 {
		t.Fatal("automatic target dialed through a group")
	}
	p.down.Store(false)
	untrusted := tg
	untrusted.roots = x509.NewCertPool()
	if untrusted.probe(ctx, p) {
		t.Fatal("automatic target accepted an untrusted certificate")
	}
}

func TestTargetRequiresFixedPrivateIP(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, "health-target.json")
	if readTarget(dir).Address.IsValid() {
		t.Fatal("missing target accepted")
	}
	for _, v := range []string{`{}`, `{"address":"198.51.100.4:443"}`, `{"address":"127.0.0.1:80"}`, `{"address":"10.0.0.1:0"}`, `{"address":"10.0.0.1:443","serverName":"x\r\ny"}`, `{"address":"10.0.0.1:443","path":"/x\n"}`, `{"address":"example.com:443"}`} {
		if err := os.WriteFile(f, []byte(v), 0600); err != nil {
			t.Fatal(err)
		}
		if readTarget(dir).Address.IsValid() {
			t.Fatalf("invalid target accepted: %s", v)
		}
	}
	if err := os.WriteFile(f, []byte(`{"address":"10.23.45.67:443","serverName":"example.com"}`), 0600); err != nil {
		t.Fatal(err)
	}
	if got := readTarget(dir); got.Path != "/generate_204" || got.Name != "example.com" || !got.Address.IsValid() {
		t.Fatal(got)
	}
}
func TestTargetLocalSetting(t *testing.T) {
	dir := t.TempDir()
	const good = "https://10.23.45.67:443/generate_204#example.com"
	if err := SetTargetURL(dir, "https://10.23.45.67#example.com"); err != nil || TargetURL(dir) != good {
		t.Fatalf("private target not persisted: %v", err)
	}
	for _, bad := range []string{"https://example.com", "http://10.0.0.1", "https://203.0.113.1", "https://127.0.0.1", "https://10.0.0.1:0", "https://10.0.0.1:443//host", "https://user@10.0.0.1", "https://10.0.0.1/path?param=x", "https://10.0.0.1/#x%0d%0ay", "https://10.0.0.1#bad..name"} {
		if err := SetTargetURL(dir, bad); err == nil || TargetURL(dir) != good {
			t.Errorf("bad edit overwrote the working target: %q", bad)
		}
	}
	for _, value := range []string{"https://[fd00::2]:8443/check#example.com", "https://[fd00::2]:443/check", "https://10.23.45.67:8443/check"} {
		if err := SetTargetURL(dir, value); err != nil || TargetURL(dir) != value {
			t.Fatalf("round trip: %s: %v", value, err)
		}
	}
	if got := readTarget(dir).host(); got != "10.23.45.67:8443" {
		t.Fatal(got)
	}
	if err := SetTargetURL(dir, ""); err != nil || TargetURL(dir) != "" {
		t.Fatal("target not cleared")
	}
	if entries, err := os.ReadDir(dir); err != nil || len(entries) != 0 {
		t.Fatal("edit leaked a temporary file")
	}
}

func TestTargetNoFallbackOrRedirect(t *testing.T) {
	tg, p := tlsFixture(t)
	ctx, end := context.WithTimeout(t.Context(), 4*time.Second)
	defer end()
	if !tg.probe(ctx, p) {
		t.Fatal("private leaf rejected")
	}
	p.down.Store(true)
	if tg.probe(ctx, p) {
		t.Fatal("bypassed blocked leaf")
	}
	p.down.Store(false)
	if tg.probe(ctx, fixtureGroup(t, C.URLTest, "auto", p)) || tg.probe(ctx, fixtureLeaf("DIRECT", "")) || p.calls.Load() != 2 {
		t.Fatal("non-leaf dialed")
	}
	bad := tg
	bad.Name = "wrong.invalid"
	if bad.probe(ctx, p) {
		t.Fatal("wrong certificate accepted")
	}
	for _, path := range []string{"/200", "/redirect"} {
		bad = tg
		bad.Path = path
		if bad.probe(ctx, p) {
			t.Fatal(path)
		}
	}
	bad.Path = "/hang"
	short, cancel := context.WithTimeout(ctx, 150*time.Millisecond)
	defer cancel()
	if bad.probe(short, p) {
		t.Fatal("silent response accepted")
	}
}
