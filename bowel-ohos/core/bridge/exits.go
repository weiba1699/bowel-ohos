package bridge

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"time"

	"github.com/oboo/moho/internal/locate"
	"github.com/oboo/moho/internal/mihomo"
	"gopkg.in/yaml.v3"
)

const (
	probeUser = "bowel"
	// Share one budget across the whole pass, regardless of route count.
	probeTimeout = 4 * time.Second
	// Retry missing measurements on a later refresh, never in a tight loop.
	probeRetry = 10 * time.Second
	// directNode is the name the core and the location cache give the phone's own way out.
	directNode = "DIRECT"
	// youEvery is how long a measured place of the phone is kept before
	// measuring again: phones travel.
	youEvery = 6 * time.Hour
)

// lockProbe gives the probe listener a password. Unlike on a Mac, any app on
// the phone could otherwise use a listener on 127.0.0.1 as a way out through
// the user's nodes. A core already running keeps the password it started with.
func (x *bridge) lockProbe(cfg map[string]any) error {
	pass := ""
	if c, _ := x.core(); c != nil {
		if u := x.probeLogin(); u != nil {
			pass, _ = u.Password()
		}
	}
	if pass == "" {
		b := make([]byte, 16)
		if _, err := rand.Read(b); err != nil {
			return err
		}
		pass = hex.EncodeToString(b)
	}
	ls, _ := cfg["listeners"].([]any)
	for _, l := range ls {
		if m, ok := l.(map[string]any); ok {
			m["users"] = []any{map[string]any{"username": probeUser, "password": pass}}
		}
	}
	// Set along with a user's own proxy password; it would open this one too.
	delete(cfg, "skip-auth-prefixes")
	return nil
}

// probeLogin reads the password from the config the core runs on, so that it
// is still known when the app restarts under a tunnel that kept going.
func (x *bridge) probeLogin() *url.Userinfo {
	raw, err := os.ReadFile(filepath.Join(x.dir, "config.yaml"))
	if err != nil {
		return nil
	}
	var cfg struct {
		Listeners []struct {
			Users []struct {
				Username string `yaml:"username"`
				Password string `yaml:"password"`
			} `yaml:"users"`
		} `yaml:"listeners"`
	}
	if yaml.Unmarshal(raw, &cfg) != nil || len(cfg.Listeners) == 0 || len(cfg.Listeners[0].Users) == 0 {
		return nil
	}
	u := cfg.Listeners[0].Users[0]
	return url.UserPassword(u.Username, u.Password)
}

// locateExits measures where the routes' current nodes really exit. Nodes
// with no working test are skipped: a subscription's fake "traffic left"
// nodes can only time out.
func (x *bridge) locateExits() {
	if !x.locating.CompareAndSwap(false, true) {
		return
	}
	defer x.locating.Store(false)
	c, err := x.core()
	if err != nil {
		return
	}
	deadline := time.Now().Add(probeTimeout)
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	im := x.importedNow()
	x.mu.Lock()
	px, prov := x.proxies, x.provNodes
	x.mu.Unlock()
	// Measure route exits before spending any remaining time on the phone.
	found, stalled := false, false
	seen := map[string]bool{}
	for _, r := range x.routes() {
		if time.Until(deadline) < time.Second {
			break // don't start a selector with only a sliver of the budget
		}
		n := x.nodeOf(px, prov, r, im)
		if r.Direct || n == "" || terminalExit(n) || seen[n] {
			continue
		}
		seen[n] = true
		got, err := x.probeNode(ctx, c, n, px[n])
		found = found || got
		if errors.Is(err, context.Canceled) {
			return
		}
		if errors.Is(err, locate.ErrSelectTimeout) {
			// Every route uses this same selector. Don't repeat its failed
			// retry for the other nodes. A trace miss only affects one node.
			stalled = true
			break
		}
	}
	if found {
		x.push()
	}
	if !stalled && time.Until(deadline) >= time.Second {
		x.probeYou(ctx, c)
	}
}

// locateYou measures where the phone is, for the map's starting point. With
// the core up it goes out through the core's DIRECT, as this app's own traffic
// would otherwise leave through the node. With the VPN off there is no core
// and nothing in the way, so the app asks itself. In between it waits: a
// request made now could leave through a tunnel that's coming up.
func (x *bridge) locateYou() {
	ctx, cancel := context.WithTimeout(context.Background(), probeTimeout)
	defer cancel()
	c, _ := x.core()
	x.probeYou(ctx, c)
}

func (x *bridge) probeYou(ctx context.Context, c *mihomo.Client) {
	r := x.loc.Guess(directNode, "")
	if r.Source == locate.SourceProbe && r.Place != nil && time.Since(r.At) < youEvery {
		return
	}
	x.mu.Lock()
	if x.client != c || (c == nil && x.vpn != "off") || time.Since(x.youProbed) < probeRetry {
		x.mu.Unlock()
		return
	}
	x.youProbed = time.Now()
	x.mu.Unlock()
	var got locate.Result
	if c != nil {
		got, _ = x.loc.Probe(ctx, c, probePort, directNode)
	} else {
		got, _ = x.loc.Direct(ctx)
	}
	if got.Place != nil {
		x.push()
	}
}

// youPlace is where the phone was last measured to be, nil if that's unknown.
func (x *bridge) youPlace() *placeData {
	r := x.loc.Guess(directNode, "")
	if r.Source != locate.SourceProbe || r.Place == nil {
		return nil
	}
	p := r.Place
	return &placeData{Country: p.Country, City: p.City, Flag: p.Flag, Lat: p.Lat, Lon: p.Lon}
}

// probeNode reports whether it learned the node's place.
func (x *bridge) probeNode(ctx context.Context, c *mihomo.Client, node string, p mihomo.Proxy) (bool, error) {
	if l := len(p.History); l == 0 || p.History[l-1].Delay == 0 {
		return false, nil
	}
	if x.loc.Guess(node, display(node)).Source == locate.SourceProbe {
		return false, nil
	}
	x.mu.Lock()
	if x.client != c {
		x.mu.Unlock()
		return false, context.Canceled
	}
	if time.Since(x.probedAt[node]) < probeRetry {
		x.mu.Unlock()
		return false, nil
	}
	if x.probedAt == nil {
		x.probedAt = map[string]time.Time{}
	}
	x.probedAt[node] = time.Now()
	x.mu.Unlock()
	r, err := x.loc.Probe(ctx, c, probePort, node)
	return r.Place != nil, err
}

// located puts a measured exit in place of the guess from the node's name.
func (x *bridge) located(n nodeData) nodeData {
	r := x.loc.Guess(n.Name, n.Display)
	if r.Source == locate.SourceProbe && r.Place != nil {
		p := r.Place
		n.Where = placeData{Country: p.Country, City: p.City, Flag: p.Flag, Lat: p.Lat, Lon: p.Lon}
		n.Source = "实测"
		n.IP, n.ASN, n.Org = r.IP, r.ASN, r.Org
	}
	return n
}
