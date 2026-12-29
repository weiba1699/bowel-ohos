package health

import (
	"context"
	"encoding/json"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/component/dialer"
	C "github.com/metacubex/mihomo/constant"
	mt "github.com/metacubex/mihomo/tunnel"
)

// All access to outbound is serialized by the engine gate. The path retains
// the actual provider objects, even when their names aren't in mt.Proxies().
type outbound struct {
	pinned *proxyPath
	failed map[nodeID]time.Time
}

type nodeID struct{ provider, name string }

func nodeIDOf(p C.Proxy) nodeID { return nodeID{p.ProxyInfo().ProviderName, p.Name()} }

type proxyPath struct {
	mode mt.TunnelMode
	root C.Proxy
	hops []proxyHop
	leaf C.Proxy
}

type proxyHop struct {
	group    C.Proxy
	member   C.Proxy
	fixed    string
	revision uint64
}

// Supplied by the OHOS build of mihomo. A repeated manual choice, including
// clearing an override, is a write even when the resolved member is unchanged.
type versionedSelection interface {
	BowelSelection() (member C.Proxy, fixed string, revision uint64)
	BowelCompareAndSet(revision uint64, name string) (newRevision uint64, ok bool)
}

func proxyNameOK(name string) bool {
	switch strings.ToUpper(strings.TrimSpace(name)) {
	case "", "DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE", "PASS", "PASS-RULE", "DNS", "DNS-OUT", "RE-MATCH", "REMATCH", "MOHO-PROBE":
		return false
	}
	return true
}

func singleLeaf(p C.Proxy) bool {
	if p == nil || !proxyNameOK(p.Name()) {
		return false
	}
	switch p.Type() {
	case C.Shadowsocks, C.ShadowsocksR, C.Snell, C.Socks5, C.Http, C.Vmess,
		C.Vless, C.Trojan, C.Hysteria, C.Hysteria2, C.WireGuard, C.Tuic, C.Ssh,
		C.Mieru, C.AnyTLS, C.Sudoku, C.Masque, C.TrustTunnel, C.ShadowQuic, C.OpenVPN, C.GostRelay:
		info := p.ProxyInfo()
		return info.DialerProxy == "" && (info.Interface == "" || info.Interface == dialer.DefaultInterface.Load())
	}
	return false
}

// URLTest and Fallback expose explicit overrides only as "fixed" in
// v1.19.33. Ignore "now": it can change on every health check.
func explicitChoice(p C.Proxy) string {
	switch g := p.Adapter().(type) {
	case *outboundgroup.URLTest, *outboundgroup.Fallback:
		data, _ := g.MarshalJSON()
		var state struct {
			Fixed string `json:"fixed"`
		}
		_ = json.Unmarshal(data, &state)
		return state.Fixed
	}
	return ""
}

func snapshotHop(p C.Proxy) proxyHop {
	h := proxyHop{group: p}
	if v, ok := p.Adapter().(versionedSelection); ok {
		h.member, h.fixed, h.revision = v.BowelSelection()
		return h
	}
	h.member = p.Unwrap(nil, false)
	if p.Type() == C.Selector && h.member != nil {
		// Stock mihomo exposes the effective selection only for a Selector.
		h.fixed = h.member.Name()
	} else {
		h.fixed = explicitChoice(p)
	}
	return h
}

func (r *proxyPath) valid() bool {
	for _, h := range r.hops {
		if h.group.Type() == C.Selector {
			if snapshotHop(h.group) != h {
				return false
			}
			continue
		}
		g, ok := h.group.Adapter().(interface{ Proxies() []C.Proxy })
		if !ok || !slices.Contains(g.Proxies(), h.member) {
			return false
		}
		if v, ok := g.(versionedSelection); ok {
			_, fixed, revision := v.BowelSelection()
			if fixed != h.fixed || revision != h.revision {
				return false
			}
		} else if explicitChoice(h.group) != h.fixed {
			return false
		}
	}
	return singleLeaf(r.leaf)
}

func resolvePath(mode mt.TunnelMode, root C.Proxy, previous *proxyPath) *proxyPath {
	if previous != nil && previous.mode == mode && previous.root == root && previous.valid() {
		return previous
	}
	r := &proxyPath{mode: mode, root: root}
	p := root
	for depth := 0; depth < 16 && p != nil && proxyNameOK(p.Name()); depth++ {
		switch p.Type() {
		case C.Selector, C.URLTest, C.Fallback, C.LoadBalance:
			h := snapshotHop(p)
			// URLTest may still have a cached winner after a provider refresh.
			if g, ok := p.Adapter().(interface{ Proxies() []C.Proxy }); ok && !slices.Contains(g.Proxies(), h.member) {
				return nil
			}
			r.hops = append(r.hops, h)
			p = h.member
		default:
			if singleLeaf(p) {
				r.leaf = p
				return r
			}
			return nil
		}
	}
	return nil
}

// Prefer MATCH. A split config ending in MATCH,DIRECT can still route
// earlier rules through a real proxy. Never guess from the provider list.
func activePath(previous *proxyPath) *proxyPath {
	mode, proxies := mt.Mode(), mt.Proxies()
	resolve := func(name string) *proxyPath {
		if !proxyNameOK(name) {
			return nil
		}
		return resolvePath(mode, proxies[name], previous)
	}
	switch mode {
	case mt.Global:
		return resolve("GLOBAL")
	case mt.Rule:
		var first *proxyPath
		for _, rule := range mt.Rules() {
			if w, ok := rule.(C.RuleWrapper); ok && w.IsDisabled() {
				continue
			}
			if rule.RuleType() == C.MATCH {
				if r := resolve(rule.Adapter()); r != nil {
					return r
				}
				break
			}
			if first == nil && rule.RuleType() != C.SubRules {
				first = resolve(rule.Adapter())
			}
		}
		return first
	}
	return nil
}

func (o *outbound) pin() C.Proxy {
	o.pinned = activePath(o.pinned)
	if o.pinned == nil {
		return nil
	}
	return o.pinned.leaf
}

type switchGroup interface {
	outboundgroup.ProxyGroup
	outboundgroup.SelectAble
}

// An ordered fallback can wrap each provider leaf in a one-member selector.
// Other subgroups are separate strategies and are never candidates.
func candidate(group switchGroup, member C.Proxy) C.Proxy {
	if group.Type() == C.Fallback && member.Type() == C.Selector && proxyNameOK(member.Name()) {
		step, ok := member.Adapter().(outboundgroup.ProxyGroup)
		if !ok || len(step.Proxies()) != 1 {
			return nil
		}
		member = step.Unwrap(nil, false)
	}
	if !singleLeaf(member) {
		return nil
	}
	return member
}

func (r *proxyPath) switchAt() (int, switchGroup) {
	for i, h := range r.hops {
		g, ok := h.group.Adapter().(switchGroup)
		if !ok {
			break
		}
		if h.member == r.leaf || g.Type() == C.Fallback {
			if candidate(g, h.member) == r.leaf {
				return i, g
			}
			break
		}
	}
	return 0, nil
}

func (r *proxyPath) live() bool {
	// A former automatic winner is valid for repeated probes, but its failure
	// cannot authorize a write over the group's current choice.
	now := activePath(nil)
	return now != nil && now.mode == r.mode && now.root == r.root && now.leaf == r.leaf && slices.Equal(now.hops, r.hops)
}

// changed lets L2 distinguish a superseded pin from exhausted candidates.
// The engine holds the gate and decides when to drop the pin and check again.
func (o *outbound) changed() bool {
	return o.pinned != nil && !o.pinned.live()
}

// Use the revision captured with the failed leaf. A failed CAS must never
// fall back to an unconditional write, even when the names still match.
func selectMember(g switchGroup, revision uint64, name string) (uint64, bool) {
	if v, ok := g.(versionedSelection); ok {
		return v.BowelCompareAndSet(revision, name)
	}
	// On stock v1.19.33 all writers must share the gate. Set may run a
	// blocking health check. ForceSet does not change stored preferences.
	g.ForceSet(name)
	return 0, true
}

func (o *outbound) switchNode(ctx context.Context, gate *sync.Mutex, probe func(context.Context, C.Proxy) bool) bool {
	if ctx.Err() != nil || !gate.TryLock() {
		return false
	}
	held := true
	defer func() {
		if held {
			gate.Unlock()
		}
	}()
	r := o.pinned
	if r == nil || !r.live() {
		return false
	}
	i, g := r.switchAt()
	if g == nil {
		return false
	}
	h := r.hops[i]
	device, binding := dialer.DefaultInterface.Load(), physical.Load()
	members := slices.Clone(g.Proxies())
	counts := make(map[string]int, len(members))
	for _, m := range members {
		counts[m.Name()]++
	}
	// ForceSet addresses a member by name alone, including during rollback.
	if counts[h.member.Name()] != 1 {
		return false
	}
	if o.failed == nil {
		o.failed = make(map[nodeID]time.Time)
	}
	now := time.Now()
	for id, until := range o.failed {
		if !now.Before(until) {
			delete(o.failed, id)
		}
	}
	o.failed[nodeIDOf(r.leaf)] = now.Add(5 * time.Minute)
	attempts := 0
	for _, m := range members {
		if attempts == 3 || ctx.Err() != nil {
			break
		}
		if m == h.member || counts[m.Name()] != 1 {
			continue
		}
		leaf := candidate(g, m)
		if leaf == nil || !leaf.AliveForTestUrl(C.DefaultTestURL) {
			continue
		}
		id := nodeIDOf(leaf)
		if _, blocked := o.failed[id]; blocked {
			continue
		}
		attempts++
		gate.Unlock()
		held = false
		test, cancel := context.WithTimeout(ctx, 900*time.Millisecond)
		ok := probe(test, leaf) && test.Err() == nil
		cancel()
		if ctx.Err() != nil || !gate.TryLock() {
			return false
		}
		held = true
		if o.pinned != r || device != dialer.DefaultInterface.Load() || physical.Load() != binding || !r.live() ||
			!slices.Equal(members, g.Proxies()) || candidate(g, m) != leaf || ctx.Err() != nil {
			return false
		}
		if !ok {
			o.failed[id] = time.Now().Add(5 * time.Minute)
			continue
		}
		revision, committed := selectMember(g, h.revision, m.Name())
		if !committed {
			return false
		}
		after := activePath(nil)
		if ctx.Err() == nil && after != nil && after.mode == r.mode && after.root == r.root && after.leaf == leaf && len(after.hops) > i &&
			after.hops[i].group == h.group && after.hops[i].member == m && after.hops[i].revision == revision &&
			slices.Equal(after.hops[:i], r.hops[:i]) && slices.Equal(members, g.Proxies()) {
			o.pinned = after
			return true
		}
		// Restore the raw override only if our write is still the latest one.
		selectMember(g, revision, h.fixed)
		return false
	}
	return false
}
