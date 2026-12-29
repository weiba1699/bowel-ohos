// Package health runs in the VPN extension, in the same process as mihomo.
package health

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	C "github.com/metacubex/mihomo/constant"
)

// An optional private HTTPS 204 endpoint overrides the automatic public target.
// Both targets dial only through the selected leaf, never through a selector or
// a direct transport. Public names are passed to the proxy without resolving.
type target struct {
	roots   *x509.CertPool // nil uses the platform trust store
	Address netip.AddrPort `json:"address"`
	Name    string         `json:"serverName"`
	Path    string         `json:"path"`
}

const (
	targetFile        = "health-target.json"
	defaultTargetName = "www.gstatic.com"
)

func readTarget(dir string) target {
	b, err := os.ReadFile(filepath.Join(dir, targetFile))
	var t target
	if err != nil || json.Unmarshal(b, &t) != nil {
		return target{}
	}
	return t.validated()
}

func (t target) validated() target {
	ip := t.Address.Addr()
	if !ip.IsPrivate() || ip.Zone() != "" || ip.Is4In6() || t.Address.Port() == 0 {
		return target{}
	}
	if t.Name == "" {
		t.Name = ip.String()
	}
	if t.Name != ip.String() {
		if len(t.Name) > 253 || strings.Trim(t.Name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-") != "" {
			return target{}
		}
		for _, label := range strings.Split(t.Name, ".") {
			if label == "" || len(label) > 63 || strings.HasPrefix(label, "-") || strings.HasSuffix(label, "-") {
				return target{}
			}
		}
	}
	if t.Path == "" {
		t.Path = "/generate_204"
	}
	u, err := url.ParseRequestURI(t.Path)
	if err != nil || !strings.HasPrefix(t.Path, "/") || strings.HasPrefix(t.Path, "//") || strings.ContainsAny(t.Path, " ?#\\") || u.EscapedPath() != t.Path {
		return target{}
	}
	return t
}

func (t target) host() string {
	if t.Address.IsValid() && t.Address.Port() != 443 {
		return net.JoinHostPort(t.Name, fmt.Sprint(t.Address.Port()))
	}
	if strings.Contains(t.Name, ":") {
		return "[" + t.Name + "]"
	}
	return t.Name
}

// TargetURL returns the local custom setting, or empty for automatic probing.
// The optional fragment sets the TLS/HTTP name, never the dial address. It is
// not part of the request path.
func TargetURL(dir string) string {
	t := readTarget(dir)
	if !t.Address.IsValid() {
		return ""
	}
	s := "https://" + t.Address.String() + t.Path
	if t.Name != t.Address.Addr().String() {
		s += "#" + t.Name
	}
	return s
}

// SetTargetURL never changes provider settings or the running tunnel.
func SetTargetURL(dir, value string) error {
	path := filepath.Join(dir, targetFile)
	value = strings.TrimSpace(value)
	if value == "" {
		if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
			return err
		}
		return nil
	}
	invalid := errors.New("invalid VPN target: https://IP:port/path#TLS-name")
	u, err := url.Parse(value)
	if err != nil || u.Scheme != "https" || u.User != nil || u.RawQuery != "" || u.ForceQuery || strings.HasSuffix(u.Host, ":") {
		return invalid
	}
	addr := u.Host
	if u.Port() == "" {
		addr = net.JoinHostPort(u.Hostname(), "443")
	}
	ap, err := netip.ParseAddrPort(addr)
	if err != nil {
		return invalid
	}
	t := target{Address: ap, Name: u.Fragment, Path: u.EscapedPath()}.validated()
	if !t.Address.IsValid() {
		return invalid
	}
	b, err := json.Marshal(t)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".health-target-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(b)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

func (t target) probe(ctx context.Context, p C.Proxy) bool {
	if !singleLeaf(p) || ctx.Err() != nil {
		return false
	}
	metadata := &C.Metadata{NetWork: C.TCP, Type: C.TUN, DstIP: t.Address.Addr(), DstPort: t.Address.Port()}
	if !t.Address.IsValid() {
		t.Name, t.Path = defaultTargetName, "/generate_204"
		metadata.Host, metadata.DstPort = t.Name, 443
	}
	conn, err := p.DialContext(ctx, metadata)
	if err != nil || conn == nil {
		return false
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	secure := tls.Client(conn, &tls.Config{ServerName: t.Name, RootCAs: t.roots, MinVersion: tls.VersionTLS12})
	if err = secure.HandshakeContext(ctx); err != nil {
		return false
	}
	if _, err = fmt.Fprintf(secure, "GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", t.Path, t.host()); err != nil {
		return false
	}
	res, err := http.ReadResponse(bufio.NewReader(secure), nil)
	if err != nil {
		return false
	}
	// Close the wire before disposing a non-204 body. No redirects or body drain.
	conn.Close()
	res.Body.Close()
	return res.StatusCode == http.StatusNoContent && ctx.Err() == nil
}
