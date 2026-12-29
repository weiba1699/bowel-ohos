package health

import (
	"context"
	"fmt"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	out "github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/component/dialer"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/rules/common"
	"github.com/metacubex/mihomo/rules/wrapper"
	mt "github.com/metacubex/mihomo/tunnel"
)

func fixtureLeaf(name, provider string) C.Proxy {
	return adapter.NewProxy(out.NewBase(out.BaseOption{Name: name, ProviderName: provider, Type: C.Trojan}))
}

func fixtureGroup(t *testing.T, kind C.AdapterType, name string, members ...C.Proxy) C.Proxy {
	t.Helper()
	pd, err := provider.NewCompatibleProvider(name, members, provider.NewHealthCheck(members, "", 0, 0, true, nil))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = pd.Close() })
	opts := outboundgroup.GroupCommonOption{Name: name, URL: C.DefaultTestURL}
	empty := adapter.NewProxy(out.NewReject())
	providers := []P.ProxyProvider{pd}
	var group outboundgroup.ProxyGroup
	switch kind {
	case C.Selector:
		group, err = outboundgroup.NewSelector(opts, outboundgroup.SelectorOption{}, empty, providers)
	case C.Fallback:
		group, err = outboundgroup.NewFallback(opts, outboundgroup.FallbackOption{}, empty, providers)
	case C.URLTest:
		group, err = outboundgroup.NewURLTest(opts, outboundgroup.URLTestOption{}, empty, providers)
	case C.LoadBalance:
		group, err = outboundgroup.NewLoadBalance(opts, outboundgroup.LoadBalanceOption{Strategy: "round-robin"}, empty, providers)
	}
	if err != nil {
		t.Fatal(err)
	}
	return adapter.NewProxy(group)
}

func fixtureRoutes(t *testing.T, groups map[string]C.Proxy, rules ...C.Rule) {
	t.Helper()
	device, mode := dialer.DefaultInterface.Load(), mt.Mode()
	px, pd, oldRules, rp := mt.Proxies(), mt.Providers(), mt.Rules(), mt.RuleProviders()
	t.Cleanup(func() {
		dialer.DefaultInterface.Store(device)
		mt.SetMode(mode)
		mt.UpdateProxies(px, pd)
		mt.UpdateRules(oldRules, nil, rp)
	})
	dialer.DefaultInterface.Store("wlan0")
	mt.SetMode(mt.Rule)
	mt.UpdateProxies(groups, nil)
	mt.UpdateRules(rules, nil, nil)
}

func TestPinRoutes(t *testing.T) {
	a, b := fixtureLeaf("node", "A"), fixtureLeaf("node", "B")
	groups := map[string]C.Proxy{
		"main":       fixtureGroup(t, C.Selector, "main", a),
		"split":      b,
		"GLOBAL":     fixtureGroup(t, C.Selector, "GLOBAL", b),
		"MOHO-PROBE": fixtureGroup(t, C.Selector, "MOHO-PROBE", b),
	}
	disabled := wrapper.NewRuleWrapper(common.NewMatch("split"))
	disabled.SetDisabled(true)
	fixtureRoutes(t, groups, disabled, common.NewDomain("site.example", "split"), common.NewMatch("main"))
	var o outbound
	if o.pin() != a {
		t.Fatal("MATCH did not take precedence")
	}
	mt.SetMode(mt.Global)
	if o.pin() != b {
		t.Fatal("GLOBAL did not replace the rule path")
	}
	mt.SetMode(mt.Direct)
	if o.pin() != nil {
		t.Fatal("direct mode produced a proxy")
	}
	mt.SetMode(mt.Rule)
	mt.UpdateRules([]C.Rule{common.NewDomain("site.example", "split"), common.NewMatch("DIRECT")}, nil, nil)
	if o.pin() != b {
		t.Fatal("split proxy rule was ignored")
	}
	mt.UpdateRules([]C.Rule{common.NewMatch("MOHO-PROBE"), common.NewMatch("main")}, nil, nil)
	if o.pin() != nil {
		t.Fatal("location probe or unreachable rule selected")
	}
	mt.UpdateRules([]C.Rule{common.NewMatch("main")}, nil, nil)
	for _, kind := range []C.AdapterType{C.Direct, C.Pass, C.PassRule, C.Reject, C.RejectDrop, C.Compatible, C.Rematch, C.Dns, C.Relay, C.Tailscale, C.ZeroTier, C.EasyTier} {
		groups["main"] = adapter.NewProxy(out.NewBase(out.BaseOption{Name: "custom", Type: kind}))
		if o.pin() != nil {
			t.Errorf("%v counted as a single proxy", kind)
		}
	}
	for _, name := range []string{" DIRECT ", "reject", "MOHO-PROBE", "REJECT-DROP", ""} {
		groups["main"] = fixtureLeaf(name, "A")
		if o.pin() != nil {
			t.Errorf("reserved name %q accepted", name)
		}
	}
}

type changingGroup struct {
	*out.Base
	members []C.Proxy
	winner  C.Proxy
	unwraps int
}

func (g *changingGroup) Proxies() []C.Proxy { return g.members }
func (g *changingGroup) Unwrap(_ *C.Metadata, touch bool) C.Proxy {
	if touch {
		panic("pin touched a provider")
	}
	g.unwraps++
	return g.winner
}

func TestPinStableAcrossAutomaticChanges(t *testing.T) {
	for _, kind := range []C.AdapterType{C.URLTest, C.Fallback, C.LoadBalance} {
		t.Run(kind.String(), func(t *testing.T) {
			a, b, manual := fixtureLeaf("node", "A"), fixtureLeaf("node", "B"), fixtureLeaf("manual", "A")
			g := &changingGroup{Base: out.NewBase(out.BaseOption{Name: "strategy", Type: kind}), members: []C.Proxy{b, a}, winner: a}
			root := fixtureGroup(t, C.Selector, "main", adapter.NewProxy(g), manual)
			fixtureRoutes(t, map[string]C.Proxy{"main": root}, common.NewMatch("main"))
			var o outbound
			if o.pin() != a {
				t.Fatal("wrong initial winner")
			}
			g.winner = b
			if o.pin() != a || o.pin() != a || g.unwraps != 1 {
				t.Fatal("automatic change replaced the fixed provider")
			}
			if !o.changed() || o.pin() != a {
				t.Fatal("L2 did not identify the superseded pin without replacing it")
			}
			g.members = []C.Proxy{b}
			if o.pin() != b || o.changed() {
				t.Fatal("retired provider retained")
			}
			root.Adapter().(switchGroup).ForceSet(manual.Name())
			if o.pin() != manual {
				t.Fatal("manual change ignored")
			}
			reloaded := fixtureLeaf("manual", "A")
			mt.UpdateProxies(map[string]C.Proxy{"main": reloaded}, nil)
			if o.pin() != reloaded {
				t.Fatal("retained same-name object after reload")
			}
		})
	}
}

func TestPinExplicitOverrideAndLoadBalance(t *testing.T) {
	a, b := fixtureLeaf("a", "A"), fixtureLeaf("b", "B")
	px := make(map[string]C.Proxy)
	fixtureRoutes(t, px, common.NewMatch("main"))
	var o outbound
	for _, kind := range []C.AdapterType{C.URLTest, C.Fallback, C.LoadBalance} {
		group := fixtureGroup(t, kind, "main", a, b)
		px["main"] = group
		if o.pin() != a {
			t.Fatal("wrong initial winner")
		}
		if kind == C.LoadBalance {
			group.Unwrap(nil, true)
			if group.Unwrap(nil, false) != b || o.pin() != a {
				t.Fatal("round-robin advanced the pin")
			}
			if o.switchNode(t.Context(), new(sync.Mutex), nil) {
				t.Fatal("load balancing has no explicit selection")
			}
			continue
		}
		group.Adapter().(switchGroup).ForceSet(b.Name())
		if o.pin() != b {
			t.Fatalf("%v override not picked up", kind)
		}
	}
}

func TestSwitchSameGroup(t *testing.T) {
	for _, kind := range []C.AdapterType{C.Selector, C.URLTest, C.Fallback} {
		t.Run(kind.String(), func(t *testing.T) {
			one, bad, good := fixtureLeaf("one", "A"), fixtureLeaf("bad", "B"), fixtureLeaf("good", "C")
			members := []C.Proxy{one, bad, good}
			if kind == C.Fallback {
				for i, m := range members {
					members[i] = fixtureGroup(t, C.Selector, fmt.Sprintf("step%d", i), m)
				}
			}
			strategy := fixtureGroup(t, kind, "strategy", members...)
			main := fixtureGroup(t, C.Selector, "main", strategy, fixtureLeaf("outside", "B"))
			global := fixtureGroup(t, C.Selector, "GLOBAL", main)
			fixtureRoutes(t, map[string]C.Proxy{"GLOBAL": global})
			mt.SetMode(mt.Global)
			var o outbound
			if o.pin() != one {
				t.Fatal("wrong initial leaf")
			}
			var gate sync.Mutex
			var tested []C.Proxy
			ok := o.switchNode(t.Context(), &gate, func(ctx context.Context, p C.Proxy) bool {
				if !gate.TryLock() {
					t.Fatal("lifecycle lock held over probe")
				}
				gate.Unlock()
				if end, set := ctx.Deadline(); !set || time.Until(end) > 900*time.Millisecond {
					t.Fatal("missing per-node timeout")
				}
				tested = append(tested, p)
				return p == good
			})
			if !ok || !slices.Equal(tested, []C.Proxy{bad, good}) || o.pin() != good || strategy.Unwrap(nil, false) != members[2] {
				t.Fatal("did not commit and pin the verified leaf in its own group")
			}
			if o.switchNode(t.Context(), &gate, func(context.Context, C.Proxy) bool { t.Fatal("retried isolated node"); return false }) {
				t.Fatal("switched back to isolated nodes")
			}
		})
	}
}

func TestSwitchRepeatedManualChoice(t *testing.T) {
	for _, kind := range []C.AdapterType{C.Selector, C.URLTest, C.Fallback} {
		t.Run(kind.String(), func(t *testing.T) {
			a, b := fixtureLeaf("a", "A"), fixtureLeaf("b", "B")
			p := fixtureGroup(t, kind, "main", a, b)
			g := p.Adapter().(switchGroup)
			v, ok := g.(versionedSelection)
			if !ok {
				t.Skip("requires the OHOS group revision patch")
			}
			fixtureRoutes(t, map[string]C.Proxy{"main": p}, common.NewMatch("main"))
			g.ForceSet(a.Name())
			var o outbound
			if o.pin() != a || o.changed() {
				t.Fatal("wrong initial selection")
			}
			_, _, revision := v.BowelSelection()
			if o.switchNode(t.Context(), new(sync.Mutex), func(context.Context, C.Proxy) bool {
				if err := g.Set(a.Name()); err != nil {
					t.Fatal(err)
				}
				return true
			}) {
				t.Fatal("repeated manual choice was overridden")
			}
			member, fixed, updated := v.BowelSelection()
			if member != a || fixed != a.Name() || updated != revision+1 || !o.changed() || o.pin() != a || o.changed() {
				t.Fatal("failed to re-pin the new manual revision")
			}
		})
	}
}

func TestSwitchBoundedCandidates(t *testing.T) {
	one := fixtureLeaf("one", "A")
	members := []C.Proxy{one, fixtureLeaf("same", "A"), fixtureLeaf("same", "B"), fixtureLeaf("MOHO-PROBE", "B"),
		adapter.NewProxy(out.NewDirect()), adapter.NewProxy(out.NewReject()),
		adapter.NewProxy(out.NewBase(out.BaseOption{Name: "wrong-net", Interface: "rmnet0", Type: C.Trojan})),
		fixtureGroup(t, C.Selector, "sibling", fixtureLeaf("outside", "B"))}
	for i := range 4 {
		members = append(members, fixtureLeaf(fmt.Sprintf("candidate%d", i), "B"))
	}
	main := fixtureGroup(t, C.Selector, "main", members...)
	fixtureRoutes(t, map[string]C.Proxy{"main": main}, common.NewMatch("main"))
	var o outbound
	o.pin()
	var calls []string
	if o.switchNode(t.Context(), new(sync.Mutex), func(_ context.Context, p C.Proxy) bool {
		calls = append(calls, p.Name())
		return false
	}) || !slices.Equal(calls, []string{"candidate0", "candidate1", "candidate2"}) || o.pin() != one {
		t.Fatalf("wrong candidate set or failed switch changed selection: %v", calls)
	}
}

// Model the two narrow races which cannot be reproduced reliably by sleeping
// between a controller write and a CAS. The real group still resolves members.
type revisionGroup struct {
	switchGroup
	fixed         string
	revision      uint64
	before, after func()
	writes        []uint64
}

func (g *revisionGroup) BowelSelection() (C.Proxy, string, uint64) {
	return g.Unwrap(nil, false), g.fixed, g.revision
}

func (g *revisionGroup) ForceSet(string) { panic("unconditional write to versioned group") }

func (g *revisionGroup) manual(name string) {
	g.switchGroup.ForceSet(name)
	g.fixed = name
	g.revision++
}

func (g *revisionGroup) BowelCompareAndSet(revision uint64, name string) (uint64, bool) {
	g.writes = append(g.writes, revision)
	if g.before != nil {
		g.before()
	}
	if revision != g.revision {
		return g.revision, false
	}
	g.manual(name)
	written := g.revision
	if g.after != nil {
		g.after()
	}
	return written, true
}

func TestSwitchUsesCapturedRevision(t *testing.T) {
	for _, change := range []string{"success", "same-name", "parent", "before-cas", "after-cas", "rollback"} {
		t.Run(change, func(t *testing.T) {
			a, b, c := fixtureLeaf("a", "A"), fixtureLeaf("b", "A"), fixtureLeaf("c", "A")
			real := fixtureGroup(t, C.Selector, "inner", a, b, c)
			g := &revisionGroup{switchGroup: real.Adapter().(switchGroup), revision: 7}
			inner := adapter.NewProxy(g)
			parent := &revisionGroup{switchGroup: fixtureGroup(t, C.Selector, "outer", inner, c).Adapter().(switchGroup)}
			fixtureRoutes(t, map[string]C.Proxy{"outer": adapter.NewProxy(parent)}, common.NewMatch("outer"))
			var o outbound
			if o.pin() != a {
				t.Fatal("missing initial pin")
			}
			want, fixed, writes := a, "", []uint64{7}
			switched := o.switchNode(t.Context(), new(sync.Mutex), func(_ context.Context, p C.Proxy) bool {
				if p != b {
					t.Fatal("unexpected candidate")
				}
				switch change {
				case "success":
					want, fixed = b, "b"
				case "same-name":
					g.manual("")
					writes = nil
				case "parent":
					parent.manual("")
					writes = nil
				case "before-cas":
					g.before = func() { g.manual("c") }
					want, fixed = c, "c"
				case "after-cas":
					g.after = func() { g.manual("c") }
					want, fixed, writes = c, "c", []uint64{7, 8}
				case "rollback":
					g.after = func() { parent.manual("c") }
					writes = []uint64{7, 8}
				}
				return true
			})
			if switched != (change == "success") || g.Unwrap(nil, false) != want || g.fixed != fixed || !slices.Equal(g.writes, writes) {
				t.Fatalf("switched=%t current=%q fixed=%q CAS=%v", switched, g.Now(), g.fixed, g.writes)
			}
		})
	}
}

func TestSwitchRevalidatesAfterProbe(t *testing.T) {
	for _, change := range []string{"manual", "manual-before", "manual-same-winner", "parent", "reload", "cancel", "busy", "busy-before", "interface", "dns-refresh", "provider", "path-reset"} {
		t.Run(change, func(t *testing.T) {
			one, next, user := fixtureLeaf("one", "A"), fixtureLeaf("next", "A"), fixtureLeaf("user", "A")
			strategy := fixtureGroup(t, C.URLTest, "auto", one, next, user)
			main := fixtureGroup(t, C.Selector, "main", strategy, user)
			fixtureRoutes(t, map[string]C.Proxy{"main": main}, common.NewMatch("main"))
			var gate sync.Mutex
			var o outbound
			o.pin()
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			want := one
			if change == "busy-before" {
				gate.Lock()
				defer gate.Unlock()
			}
			if change == "manual-before" {
				strategy.Adapter().(switchGroup).ForceSet(user.Name())
				want = user
			}
			called := false
			ok := o.switchNode(ctx, &gate, func(_ context.Context, p C.Proxy) bool {
				if called || p != next || !gate.TryLock() {
					t.Fatal("wrong or locked probe")
				}
				called = true
				switch change {
				case "manual":
					strategy.Adapter().(switchGroup).ForceSet(user.Name())
					want = user
				case "manual-same-winner":
					strategy.Adapter().(switchGroup).ForceSet(one.Name())
				case "parent":
					main.Adapter().(switchGroup).ForceSet(user.Name())
				case "reload":
					mt.UpdateProxies(map[string]C.Proxy{"main": fixtureGroup(t, C.Selector, "main", strategy)}, nil)
				case "cancel":
					cancel()
				case "busy":
					return true
				case "interface":
					dialer.DefaultInterface.Store("rmnet0")
				case "dns-refresh":
					saveBinding(t)
					if err := refreshBinding("wlan0", nil); err != nil {
						t.Fatal(err)
					}
				case "provider":
					// Simulate replacement with the exact same name and provider.
					strategy.Adapter().(switchGroup).Proxies()[1] = fixtureLeaf("next", "A")
				case "path-reset":
					o = outbound{}
				}
				gate.Unlock()
				return true
			})
			if change == "busy" {
				gate.Unlock()
			}
			if ok || called != (change != "manual-before" && change != "busy-before") || strategy.Unwrap(nil, false) != want {
				t.Fatal("stale switch or overridden manual choice")
			}
		})
	}
}
