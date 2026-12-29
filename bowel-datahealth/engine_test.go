package health

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rules/common"
	mt "github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

func fixtureEngine(t *testing.T) (*Engine, *testLeaf, *testLeaf) {
	t.Helper()
	saveBinding(t)
	tg, a := tlsFixture(t)
	b := &testLeaf{Proxy: fixtureLeaf("b", "p"), endpoint: a.endpoint}
	group := fixtureGroup(t, C.Selector, "main", a, b)
	fixtureRoutes(t, map[string]C.Proxy{"main": group}, common.NewMatch("main"))
	old := mt.Status()
	mt.OnRunning()
	t.Cleanup(func() {
		switch old {
		case mt.Inner:
			mt.OnInnerLoading()
		case mt.Suspend:
			mt.OnSuspend()
		}
	})
	ctx, cancel := context.WithCancel(t.Context())
	t.Cleanup(cancel)
	e := &Engine{ctx: ctx, stop: cancel, dir: t.TempDir(), gate: &sync.Mutex{}, target: tg, tun: func(context.Context) bool { return true }, change: make(chan struct{}, 1), slot: make(chan struct{}, 1)}
	e.network.Store(&network{Device: "wlan0", ID: 30})
	return e, a, b
}
func observe(t *testing.T, e *Engine, level string) outcome {
	t.Helper()
	done := make(chan outcome, 2)
	go e.attempt(e.ctx, level, *e.network.Load(), done)
	select {
	case r := <-done:
		if r.reason == "" || len(done) != 0 {
			t.Fatal("missing or duplicated outcome")
		}
		return r
	case <-time.After(probeLimit + 500*time.Millisecond):
		t.Fatal("unbounded attempt")
		return outcome{}
	}
}
func Test130TerminalResults(t *testing.T) {
	e, a, b := fixtureEngine(t)
	m := machine{}
	var ok, fail int
	for i := 1; i <= 130; i++ {
		a.down.Store(i%2 == 0)
		r := observe(t, e, "periodic")
		if r.reason == "verified" {
			ok++
		} else if r.reason == "exit" {
			fail++
		} else {
			t.Fatal(r)
		}
		m.complete(time.Now(), "periodic", r)
		m.publish(e)
		var snap Report
		if err := json.Unmarshal([]byte(e.Call("planeHealth", "{}")), &snap); err != nil || snap.Seq != uint64(i) || m.eventID != uint64(i) || len(snap.Events) > 16 || snap.Healthy != (i%2 != 0) {
			t.Fatalf("round %d: %v %+v", i, err, snap)
		}
		msg := snap.Events[len(snap.Events)-1]
		if strings.Count(msg, "probe ok")+strings.Count(msg, "probe fail") != 1 || strings.Contains(msg, "pending") {
			t.Fatal(msg)
		}
	}
	if ok != 65 || fail != 65 || a.calls.Load() != 130 || b.calls.Load() != 0 {
		t.Fatalf("ok=%d fail=%d calls=%d/%d", ok, fail, a.calls.Load(), b.calls.Load())
	}
	t.Logf("total=130 ok=%d fail=%d pending=0 retained=%d", ok, fail, len(m.Events))
}
func TestHardDeadlineAndLateWorker(t *testing.T) {
	e, _, _ := fixtureEngine(t)
	release := make(chan struct{})
	var once sync.Once
	end := func() { once.Do(func() { close(release) }) }
	defer end()
	e.tun = func(context.Context) bool { <-release; return true }
	done := make(chan outcome, 2)
	go e.attempt(e.ctx, "periodic", *e.network.Load(), done)
	var result outcome
	select {
	case result = <-done:
	case <-time.After(3500 * time.Millisecond):
		t.Fatal("no terminal timeout")
	}
	if result.reason != "timeout" || result.elapsed < 2900*time.Millisecond || result.elapsed > 3400*time.Millisecond {
		t.Fatal(result)
	}
	for range 3 {
		if r := observe(t, e, "confirm"); r.reason != "worker_busy" {
			t.Fatal(r)
		}
	}
	end()
	select {
	case duplicate := <-done:
		t.Fatalf("second outcome: %v", duplicate)
	case <-time.After(100 * time.Millisecond):
	}
	if r := observe(t, e, "periodic"); r.reason != "verified" {
		t.Fatal(r)
	}
	t.Logf("timeout=%v lateResults=0", result.elapsed)
}
func TestSilentTargetWithLiveFlows(t *testing.T) {
	e, a, b := fixtureEngine(t)
	m := machine{}
	m.complete(time.Now(), "initial", observe(t, e, "initial"))
	a.silent.Store(true)
	r := observe(t, e, "periodic")
	if r.reason != "timeout" || r.selected != a.Name() {
		t.Fatal("lost the verified TUN path at the target deadline", r)
	}
	now := time.Now()
	for range 4 {
		m.lastReturn = now.Add(-heartbeat)
		level, _ := m.complete(now, "periodic", r)
		if m.State != "healthy" || m.Reason != "forwarded" || !m.Healthy || level != "periodic" || m.Action != "" || b.calls.Load() != 0 {
			t.Fatal(m.Report)
		}
		now = now.Add(interval)
	}
	m.complete(now, "periodic", r)
	if m.Healthy {
		t.Fatal("expired traffic masked a timeout")
	}
	m.lastReturn = now
	m.complete(now, "periodic", outcome{reason: "timeout"})
	if m.Healthy || m.leaf != "" {
		t.Fatal("a blocked TUN check used previous traffic")
	}
}

func TestTunRequiredForHealthyExit(t *testing.T) {
	e, a, _ := fixtureEngine(t)
	e.tun = func(context.Context) bool { return false }
	if r := observe(t, e, "periodic"); r.reason != "tun" || a.calls.Load() != 0 {
		t.Fatal(r)
	}
	e.tun = func(context.Context) bool { panic("test") }
	if r := observe(t, e, "periodic"); r.reason != "worker_error" {
		t.Fatal(r)
	}
}
func TestStaticFailureRecovery(t *testing.T) {
	for _, success := range []string{"L1", "L2", "L3"} {
		t.Run(success, func(t *testing.T) {
			e, a, b := fixtureEngine(t)
			m := machine{}
			now := time.Now()
			step := func(level string) string {
				r := observe(t, e, level)
				next, delay := m.complete(now, level, r)
				m.publish(e)
				now = now.Add(delay)
				return next
			}
			level := step("initial")
			if m.State != "healthy" {
				t.Fatal(m.Events)
			}
			a.down.Store(true)
			for i := 1; i <= 3; i++ {
				level = step(level)
				if i < 3 && m.State != "healthy" {
					t.Fatal("early death")
				}
			}
			if m.State != "degraded" || level != "L1" || m.Action != "" {
				t.Fatal(m.Events)
			}
			edge := m.DegradedAt
			before := physical.Load()
			if success == "L1" {
				a.down.Store(false)
			}
			level = step(level)
			if before == physical.Load() {
				t.Fatal("same-network L1 skipped")
			}
			if success != "L1" {
				if level != "L2" || m.Action != "" {
					t.Fatal(m.Events)
				}
				b.down.Store(success == "L3")
				level = step(level)
			} else if b.calls.Load() != 0 {
				t.Fatal("L1 unnecessarily switched nodes")
			}
			if success == "L3" {
				if m.Action != "L3" || m.State != "degraded" || b.calls.Load() != 1 {
					t.Fatal(m.Events)
				}
				m.complete(m.rebuildAfter.Add(-time.Millisecond), "L2", outcome{reason: "exit"})
				if m.Action != "" {
					t.Fatal("L3 inside cooldown")
				}
			} else if m.State != "healthy" || m.Action != "" || level != "periodic" || (success == "L2" && e.path.pin() != b) {
				t.Fatal(m.Events)
			}
			if edge == 0 || m.DegradedAt != edge {
				t.Fatalf("degraded edge lost before the next poll: %+v", m.Report)
			}
			t.Log(m.Events)
		})
	}
}
func TestAutomaticTargetCompletesAndRecovers(t *testing.T) {
	e, _, _ := fixtureEngine(t)
	tg, a := automaticTLSFixture(t)
	b := &testLeaf{Proxy: fixtureLeaf("b", "p"), endpoint: a.endpoint, domain: true}
	group := fixtureGroup(t, C.Selector, "main", a, b)
	mt.UpdateProxies(map[string]C.Proxy{"main": group}, nil)
	e.target = readTarget(e.dir)
	e.target.roots = tg.roots
	if TargetURL(e.dir) != "" || e.target.Address.IsValid() {
		t.Fatal("automatic mode became a custom target")
	}
	m := machine{Report: Report{State: "verifying"}}
	now := time.Now()
	step := func(level string) string {
		next, delay := m.complete(now, level, observe(t, e, level))
		m.publish(e)
		now = now.Add(delay)
		if strings.Contains(e.Call("planeHealth", "{}"), "target_missing") {
			t.Fatal("automatic mode published missing-target status")
		}
		return next
	}
	level := "initial"
	for i := 1; i <= 4; i++ {
		level = step(level)
		if m.State != "healthy" || m.Reason != "verified" || !m.Healthy || m.failures != 0 || m.Action != "" || m.leaf != a.Name() || level != "periodic" {
			t.Fatalf("automatic target not healthy: next=%s %+v", level, m.Report)
		}
		if a.calls.Load() != int64(i) || b.calls.Load() != 0 || len(m.Events) != i || !strings.Contains(m.Events[i-1], "probe ok") {
			t.Fatal("did not probe only the selected leaf", m.Events)
		}
	}
	a.down.Store(true)
	for i := 1; i <= 3; i++ {
		level = step(level)
		if m.Reason != "exit" || m.failures != i || m.Healthy {
			t.Fatal("blocked selected leaf was accepted", m.Report)
		}
	}
	if m.State != "degraded" || level != "L1" || step(level) != "L2" {
		t.Fatal(m.Report)
	}
	if step("L2") != "periodic" || m.State != "healthy" || m.Reason != "verified" || m.leaf != b.Name() || e.path.pin() != b || b.calls.Load() != 1 {
		t.Fatal("automatic target did not validate the recovery candidate", m.Report)
	}
	mt.SetMode(mt.Direct)
	if r := observe(t, e, "periodic"); r.reason != "no_proxy" || a.calls.Load() != 8 || b.calls.Load() != 1 {
		t.Fatal("direct mode was accepted as a healthy proxy", r)
	}
}

func TestAutomaticTargetHardDeadline(t *testing.T) {
	e, _, _ := fixtureEngine(t)
	tg, a := automaticTLSFixture(t)
	a.silent.Store(true)
	mt.UpdateProxies(map[string]C.Proxy{"main": fixtureGroup(t, C.Selector, "main", a)}, nil)
	e.target = tg
	r := observe(t, e, "periodic")
	if r.reason != "timeout" || r.selected != a.Name() || r.elapsed < 2900*time.Millisecond || r.elapsed > 3400*time.Millisecond || a.calls.Load() != 1 {
		t.Fatal("automatic target lost the hard 3s deadline", r)
	}
}

func TestUntrustedFailureAndBusyCannotStayHealthy(t *testing.T) {
	for _, reason := range []string{"no_carrier", "no_proxy", "worker_busy", "worker_error", "config_busy", "binding"} {
		m := machine{Report: Report{State: "healthy"}}
		level := "periodic"
		for i := 0; i < 8; i++ {
			level, _ = m.complete(time.Now(), level, outcome{reason: reason})
			if strings.HasPrefix(level, "L") || m.Action != "" {
				t.Fatalf("%s caused recovery", reason)
			}
		}
		if m.State != "degraded" {
			t.Fatalf("stale healthy on %s", reason)
		}
	}
}
func TestRecheckAfterRebuildDecision(t *testing.T) {
	for _, restored := range []bool{false, true} {
		e, a, b := fixtureEngine(t)
		m := machine{}
		now := time.Now()
		a.down.Store(true)
		b.down.Store(true)
		level := "initial"
		var delay time.Duration
		for range 5 {
			level, delay = m.complete(now, level, observe(t, e, level))
			now = now.Add(delay)
		}
		if m.Action != "L3" || level != "recheck" || delay != 2*heartbeat {
			t.Fatalf("L3 left next=%s delay=%s events=%v", level, delay, m.Events)
		}
		until := m.rebuildAfter
		binding := physical.Load()
		calls := a.calls.Load()
		a.down.Store(!restored)
		level, delay = m.complete(now, level, observe(t, e, level))
		if m.Healthy != restored || level != "periodic" || delay != interval || m.Action != "" || m.rebuildAfter != until || e.path.pin() != a || a.calls.Load() != calls+1 || b.calls.Load() != 1 || binding != physical.Load() {
			t.Fatal("recheck repeated recovery or lost the original node", m.Report)
		}
		if !restored && m.State != "degraded" || restored && m.State != "healthy" || strings.Count(strings.Join(m.Events, " "), "level=recheck ") != 1 {
			t.Fatal(m.Report)
		}
	}
}

func TestRebuildOneSnapshot(t *testing.T) {
	e, a, b := fixtureEngine(t)
	a.down.Store(true)
	b.down.Store(true)
	stopped := make(chan struct{})
	go func() { defer close(stopped); e.run() }()
	defer func() { e.Stop(); <-stopped }()
	var request *Report
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
		r := e.latest.Load()
		if r != nil && request == nil && r.Action == "L3" {
			request = r
		}
		if request != nil && r.Seq > request.Seq {
			// A rejected request must not become fresh again on the next
			// heartbeat. Give the extension at least one full 1s poll first.
			if r.Action != "" || r.TS-request.TS < 1000 || r.State != "degraded" || !slices.Equal(r.Events, request.Events) {
				t.Fatalf("L3 seq=%d next=%d after=%dms action=%q state=%s", request.Seq, r.Seq, r.TS-request.TS, r.Action, r.State)
			}
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("missing L3 or subsequent heartbeat", e.latest.Load())
}

func TestEngineHeartbeatAndRestartCooldown(t *testing.T) {
	e, a, b := fixtureEngine(t)
	a.down.Store(true)
	b.down.Store(true)
	stamp := filepath.Join(e.dir, "plane-rebuild.ms")
	if err := os.WriteFile(stamp, []byte(fmt.Sprint(time.Now().UnixMilli())), 0600); err != nil {
		t.Fatal(err)
	}
	stopped := make(chan struct{})
	go func() { defer close(stopped); e.run() }()
	defer func() { e.Stop(); <-stopped }()
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		r := e.latest.Load()
		if r != nil {
			if r.Action != "" {
				t.Fatal("L3 during restarted cooldown")
			}
			if strings.Contains(strings.Join(r.Events, " "), "deferred cooldown") {
				seq := r.Seq
				time.Sleep(heartbeat + 100*time.Millisecond)
				next := e.latest.Load()
				if next.Seq <= seq || next.TS <= r.TS || len(next.Events) != len(r.Events) {
					t.Fatal("heartbeat counted as check")
				}
				e.Stop()
				if e.Call("planeHealth", "{}") != "{}" {
					t.Fatal("stopped engine published data")
				}
				return
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal(e.latest.Load())
}

func TestCoreAPIRequiresConsecutiveFailures(t *testing.T) {
	m := machine{Report: Report{State: "healthy"}}
	if m.observeCore(false) || m.observeCore(false) || m.coreFailures != 2 || m.coreDead {
		t.Fatal("core API was declared dead before three consecutive failures", m.Report)
	}
	if m.observeCore(true) || m.coreFailures != 0 {
		t.Fatal("a successful API request did not reset the failure streak", m.Report)
	}
	if m.observeCore(false) || m.observeCore(false) || !m.observeCore(false) {
		t.Fatal("three consecutive API failures did not declare the core dead", m.Report)
	}
	if !m.coreDead || m.State != "degraded" || m.Reason != "core_api" || m.Action != "core_dead" || m.Healthy {
		t.Fatal("core death did not publish a restartable degraded state", m.Report)
	}
	if !m.observeCore(false) || m.coreFailures != coreAPIFailureLimit {
		t.Fatal("a dead core lost its terminal state", m.Report)
	}
}

func TestCoreDeadSurvivesNetworkChangeWithBusyGate(t *testing.T) {
	e, a, b := fixtureEngine(t)
	e.gate.Lock()
	defer e.gate.Unlock()
	var calls atomic.Int64
	e.coreProbe = func(ctx context.Context) bool {
		calls.Add(1)
		deadline, ok := ctx.Deadline()
		if !ok || time.Until(deadline) > coreAPIProbeLimit {
			t.Error("missing 500ms core API deadline")
		}
		return false
	}
	done := make(chan struct{})
	go func() { defer close(done); e.run() }()
	defer func() { e.Stop(); <-done }()
	deadline := time.Now().Add(4 * heartbeat)
	for {
		r := e.latest.Load()
		if r != nil && r.Action == "core_dead" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("core probe stalled behind the busy gate", r)
		}
		time.Sleep(10 * time.Millisecond)
	}
	if calls.Load() != coreAPIFailureLimit || a.calls.Load()+b.calls.Load() != 0 {
		t.Fatal("wrong core failure count or dialed with busy gate")
	}
	seq := e.latest.Load().Seq
	e.Call("planeNetwork", `{"interface":"wlan0","netId":31}`)
	for deadline := time.Now().Add(time.Second); ; {
		r := e.latest.Load()
		if r.Seq > seq {
			if r.Action != "core_dead" || r.Reason != "core_api" || r.State != "degraded" || r.Healthy {
				t.Fatal("network notification masked dead core", r)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("network notification was not published")
		}
		time.Sleep(time.Millisecond)
	}
}

type trackedFlow struct {
	statistic.Tracker
	data   statistic.TrackerInfo
	closed atomic.Bool
}

func (*trackedFlow) ID() string                     { return "test-health-tracker" }
func (f *trackedFlow) Info() *statistic.TrackerInfo { return &f.data }
func (f *trackedFlow) Close() error                 { f.closed.Store(true); return nil }
func TestForwardingEvidence(t *testing.T) {
	s := statistic.DefaultManager
	m := machine{Report: Report{State: "verifying"}}
	failed := outcome{reason: "exit", selected: "a"}
	m.complete(time.Now(), "initial", failed)
	m.previousTX, m.previousRX = s.Total()
	f := &trackedFlow{}
	f.data.Metadata = &C.Metadata{Type: C.TUN}
	f.data.Chain = C.Chain{"DIRECT"}
	f.data.Start = time.Now()
	s.Join(f)
	defer s.Leave(f)
	send := func() {
		s.PushUploaded(12)
		s.PushDownloaded(37)
		f.data.UploadTotal.Add(12)
		f.data.DownloadTotal.Add(37)
		m.sample()
	}
	send()
	if m.Healthy || m.State != "verifying" || m.TX != 12 || m.RX != 37 || m.Count != 1 {
		t.Fatalf("bad direct counters %+v", m.Report)
	}
	f.data.Chain[0] = "a"
	m.sample()
	if m.Healthy || m.TX != 0 || m.RX != 0 {
		t.Fatal("stale bytes reused")
	}
	send()
	if !m.Healthy || m.Reason != "forwarded" || m.State != "healthy" || f.closed.Load() {
		t.Fatal(m.Report)
	}
	m.complete(m.lastReturn.Add(heartbeat), "periodic", failed)
	if !m.Healthy || m.State != "healthy" || m.Reason != "forwarded" {
		t.Fatal("recent return traffic ignored", m.Report)
	}
	m.complete(m.lastReturn.Add(interval), "periodic", failed)
	if m.State != "healthy" || m.Healthy || m.failures != 1 || m.DegradedAt != 0 {
		t.Fatal("expired traffic masked a failed probe", m.Report)
	}
	m.complete(time.Now(), "periodic", outcome{reason: "tun", selected: "a"})
	send()
	if m.Healthy {
		t.Fatal("TUN failure masked by stale flow")
	}
}

// Exercise the production clocks, not complete() in isolation. Drop the first
// leaf after its initial success, including all replies to L1. The other
// same-group member remains accessible over the TLS fixture.
func TestWallClockSilentExit(t *testing.T) {
	if testing.Short() {
		t.Skip("12s interval plus four 3s timeouts")
	}
	e, a, b := fixtureEngine(t)
	done := make(chan struct{})
	go func() { defer close(done); e.run() }()
	defer func() { e.Stop(); <-done }()
	var cut, dead time.Time
	t0 := time.Now()
	for time.Since(t0) < 35*time.Second {
		time.Sleep(20 * time.Millisecond)
		r := e.latest.Load()
		if r == nil {
			continue
		}
		if r.Action != "" {
			t.Fatalf("unexpected %s: %v", r.Action, r.Events)
		}
		if cut.IsZero() && r.State == "healthy" {
			a.silent.Store(true)
			cut = time.Now()
			continue
		}
		if dead.IsZero() && r.State == "degraded" {
			dead = time.Now()
			continue
		}
		if !dead.IsZero() && r.State == "healthy" {
			detected, recovered := dead.Sub(cut), time.Since(dead)
			if detected < 10*time.Second || detected > 30*time.Second || recovered > 8*time.Second || b.calls.Load() != 1 {
				t.Fatalf("detection=%s recovery=%s calls=%d %v", detected, recovered, b.calls.Load(), r.Events)
			}
			t.Logf("wall detection=%s recovery=%s events=%v", detected, recovered, r.Events)
			return
		}
	}
	t.Fatal(e.latest.Load())
}
