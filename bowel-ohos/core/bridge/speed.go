package bridge

import (
	"context"
	"slices"
	"time"

	"github.com/oboo/moho/internal/core"
	"github.com/oboo/moho/internal/mihomo"
	"github.com/oboo/moho/internal/routes"
	"github.com/oboo/moho/internal/settings"
	"github.com/oboo/moho/internal/speed"
)

// testWorkers is how many requests through nodes run at once, whoever asked
// for them.
const testWorkers = 8

// shownNode is a row the interface shows: a node, with the delay it has on
// a route's main target.
type shownNode struct {
	Node  string `json:"node"`
	Route string `json:"route"`
}

// startSpeed makes the queues every speed test goes through: requests
// through nodes, and the providers' own checks.
func (x *bridge) startSpeed() {
	x.tests = speed.NewWithContext(testWorkers, x.testTarget, x.readSpeedResults)
	x.sweeps = speed.NewWithContext(2, x.sweepProvider, nil)
}

// testTarget requests a URL through a node. The core keeps the result with
// the node, by URL, which is where it is read from. Without a core there is
// no test.
func (x *bridge) testTarget(session context.Context, t speed.Target) bool {
	x.mu.Lock()
	c, home := x.client, x.nodeHome[t.Node]
	x.mu.Unlock()
	// Disconnect resets the queue under x.mu. Check after taking the
	// snapshot so a worker waiting for the lock cannot use a new client.
	if c == nil || session.Err() != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(session, siteTimeout+time.Second)
	defer cancel()
	// The previous view can request a test before the new controller's first
	// provider snapshot. Bowel nodes carry their provider ID in the name.
	if id := providerOf(t.Node); home == "" && id != "" {
		home = "p-" + id
	}
	// A failure is the node's result too: the core has it as a delay of 0.
	if home != "" {
		_, _ = c.NodeDelay(ctx, home, t.Node, t.URL, routes.Expected(t.URL), siteTimeout)
	} else {
		_, _ = c.ProxyDelay(ctx, t.Node, t.URL, routes.Expected(t.URL), siteTimeout) // a config's own proxy or group
	}
	return true
}

// Only publish speed results for the session that requested the tests.
// Imported routing's nodes live in its own groups and in the providers of the
// config, so its page reads routing again when the results are in.
func (x *bridge) readSpeedResults(session context.Context) {
	if session.Err() == nil && x.refresh(session) == nil && session.Err() == nil {
		x.push()
		if x.importedNow() != nil {
			x.sink.Emit("routing", "null")
		}
	}
}

// importedTargets are the real nodes an imported config's group can reach,
// through its nested groups, each on url. Built-in outbounds, info entries and
// groups without any real node are left out; a node reached twice is tested
// once.
func importedTargets(px map[string]mihomo.Proxy, group, url string) []speed.Target {
	var out []speed.Target
	seen := map[string]bool{}
	var walk func(string)
	walk = func(name string) {
		if name == "" || seen[name] || terminalExit(name) || name == "PASS" || name == "PASS-RULE" || name == "COMPATIBLE" || name == "GLOBAL" || infoNode(display(name)) {
			return
		}
		seen[name] = true
		p, ok := px[name]
		if !ok {
			return
		}
		if len(p.All) == 0 {
			t := speed.Target{Node: name, URL: url}
			if !slices.Contains(out, t) {
				out = append(out, t)
			}
			return
		}
		for _, m := range p.All {
			walk(m)
		}
	}
	walk(group)
	return out
}

// importedAllTargets are every real node the imported config's groups can
// reach, each on url.
func importedAllTargets(px map[string]mihomo.Proxy, im *core.Imported, url string) []speed.Target {
	var out []speed.Target
	for _, g := range im.Groups {
		for _, t := range importedTargets(px, core.GroupName(g), url) {
			if !slices.Contains(out, t) {
				out = append(out, t)
			}
		}
	}
	return out
}

// sweepProvider has the core test a provider's nodes its own way: every
// node on every target the groups registered. name is the core's.
func (x *bridge) sweepProvider(session context.Context, name string) bool {
	x.mu.Lock()
	c := x.client
	x.mu.Unlock()
	if c == nil || session.Err() != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(session, 30*time.Second)
	defer cancel()
	_ = c.HealthCheck(ctx, name)
	return true
}

// setViewing is told what the interface shows now: rows of nodes, and the
// route whose other sites are on the page. While the tunnel is up and the
// interface is in front, what it shows is kept tested.
func (x *bridge) setViewing(nodes []shownNode, sites string, front bool) {
	x.mu.Lock()
	was := x.hidden
	x.shownNodes, x.shownSites, x.hidden = nodes, sites, !front
	if was && front {
		x.idleSent = false
	}
	x.mu.Unlock()
	if was && front {
		// Back on screen, and what it shows is what it had when it left:
		// read the core now rather than at the next slow turn.
		if c, _ := x.core(); c != nil && x.refresh(context.Background()) == nil {
			x.push()
		}
	}
	if front {
		go x.keepMeasured()
	}
}

// keepMeasured asks, in the background, for the tests nobody else runs,
// each once per test interval.
func (x *bridge) keepMeasured() {
	x.mu.Lock()
	px := x.proxies
	x.mu.Unlock()
	age := time.Duration(x.set.Get().URLTestInterval) * time.Second
	x.tests.Want(age, x.wanted(), func(t speed.Target) time.Time { return speed.Tested(px[t.Node], t.URL) })
}

// wanted is what keepMeasured asks for. One is the node a route is fixed
// on, on that route's main target: the core tests every node of a provider
// while traffic passes through any group that uses it, and then this costs
// nothing; with no traffic the core rests, and a fixed node would never be
// looked at again. Under a config's own routing the groups are the config's.
// The others are what the interface shows.
func (x *bridge) wanted() []speed.Target {
	s := x.set.Get()
	im := x.importedNow()
	all := x.routes()
	x.mu.Lock()
	px, prov, nodes, sites := x.proxies, x.provNodes, x.shownNodes, x.shownSites
	x.mu.Unlock()
	var out []speed.Target
	if im == nil {
		out = speed.Fixed(px, all, s)
	}
	for _, n := range nodes {
		if _, ok := px[n.Node]; ok {
			if t := s.TargetsOf(n.Route); len(t) > 0 { // the direct route has none
				out = append(out, speed.Target{Node: n.Node, URL: t[0].URL})
			}
		}
	}
	if r, err := x.route(sites); err == nil {
		if n := x.nodeOf(px, prov, r, im); providerOf(n) != "" {
			for i, t := range s.TargetsOf(sites) {
				if i > 0 { // the first is the main target, the route's nodes' own
					out = append(out, speed.Target{Node: n, URL: t.URL})
				}
			}
		}
	}
	return out
}

// reading is how the view reads a node's tests.
type reading struct {
	urls  map[string]string // route id → its main target; nil under a config's own routing
	stale time.Duration     // how long a failure stands
	now   time.Time
	// refusals tells the failures a site answered with a refusal; nil
	// knows of none.
	refusals *speed.Refusals
}

// refused lists the routes, by id and the default one included, on whose
// main target node name's last test failed by the site's refusal, not for
// want of an answer. None under a config's own routing.
func (rd reading) refused(name string, p mihomo.Proxy) []string {
	var out []string
	for id, u := range rd.urls {
		if rd.refusedOn(name, u, p) {
			out = append(out, id)
		}
	}
	slices.Sort(out)
	return out
}

// refusedOn says whether node name's last test of url, if it still counts,
// was the site's refusal.
func (rd reading) refusedOn(name, url string, p mihomo.Proxy) bool {
	h, ok := rd.refusals.Last(name, url, p.ResultsOf(url), rd.stale, rd.now)
	return ok && rd.refusals.Is(name, url, h)
}

func readingOf(s settings.Settings, im *core.Imported) reading {
	rd := reading{stale: speed.StaleAfter(s.HealthInterval, s.URLTestInterval), now: time.Now()}
	if im != nil {
		return rd
	}
	rd.urls = map[string]string{}
	for _, r := range routes.Build(s.Routing, nil) {
		if r.NodeGroups() {
			rd.urls[r.ID] = s.TargetsOf(r.ID)[0].URL
		}
	}
	return rd
}

// last is the delay tests end on, and whether that is a result: a failure
// older than rd.stale is none.
func (rd reading) last(name, url string, tests []mihomo.History) (ms int, ok bool) {
	h, ok := rd.refusals.Last(name, url, tests, rd.stale, rd.now)
	return h.Delay, ok
}

// tests reads p: its tests of the default route's main target, and its
// delay on each other route's (nodeData.Routes), both as
// mihomo.Proxy.ResultsOf counts them. Under a config's own
// routing no target is bowel's, and a node shows what the core last
// measured, on whatever.
func (rd reading) tests(name string, p mihomo.Proxy) (main []mihomo.History, others map[string]int) {
	if rd.urls == nil {
		return p.Results(), nil
	}
	others = map[string]int{}
	for id, u := range rd.urls {
		if ms, ok := rd.last(name, u, p.ResultsOf(u)); ok && id != routes.Default {
			others[id] = ms
		}
	}
	return p.ResultsOf(rd.urls[routes.Default]), others
}
