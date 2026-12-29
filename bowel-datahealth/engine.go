package health

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener"
	mt "github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

const (
	heartbeat           = 2 * time.Second
	interval            = 12 * time.Second
	probeLimit          = 3 * time.Second
	coreAPIProbeLimit   = 500 * time.Millisecond
	coreAPIFailureLimit = 3
	cooldown            = 31 * time.Second
)

// The final handoff is diagnostics only. It cannot carry a heartbeat or L3.
type journal struct {
	Seq     uint64   `json:"seq"`
	Events  []string `json:"events"`
	eventID uint64
}

type Report struct {
	journal
	probing    string // scheduled, but no terminal event published yet
	TS         int64  `json:"ts"`
	DegradedAt int64  `json:"degradedAt,omitempty"` // keep the edge even if recovery beats the next extension poll
	Healthy    bool   `json:"healthy"`
	Reason     string `json:"reason"`
	TX         int64  `json:"txBytes"`
	RX         int64  `json:"rxBytes"`
	Count      int    `json:"connCount"`
	ProbeMS    int64  `json:"probeMs"`
	State      string `json:"state"`
	Action     string `json:"action"`
}

type network struct {
	Device string   `json:"interface"`
	DNS    []string `json:"servers"`
	ID     int      `json:"netId"`
}

// Store and Stop are serialized by the tunnel owner. Readers, including
// the last diagnostic read after native teardown, never take that lock.
type Plane struct {
	live  atomic.Pointer[Engine]
	final atomic.Pointer[journal]
}

func (p *Plane) Load() *Engine { return p.live.Load() }

func (p *Plane) Store(e *Engine) {
	p.final.Store(nil)
	p.live.Store(e)
}

// Detach the last committed round without waiting for the scheduler, logs
// or a network worker under the tunnel owner's lifecycle lock.
func (p *Plane) Stop() {
	e := p.live.Swap(nil)
	if e == nil {
		return
	}
	e.Stop()
	r := e.latest.Swap(nil)
	if r == nil {
		return
	}
	j := r.journal
	if r.probing != "" {
		j.Seq++
		j.Events = slices.Clone(j.Events)
		j.log("probe fail level=%s reason=stopped", r.probing)
	}
	p.final.Store(&j)
}

func (p *Plane) Call(method, payload string) string {
	if method == "planeFinal" {
		if j := p.final.Swap(nil); j != nil {
			b, _ := json.Marshal(j)
			return string(b)
		}
		return "{}"
	}
	return p.Load().Call(method, payload)
}

type Engine struct {
	ctx       context.Context
	stop      context.CancelFunc
	gate      *sync.Mutex
	dir       string
	target    target
	tun       func(context.Context) bool
	path      outbound
	network   atomic.Pointer[network]
	latest    atomic.Pointer[Report]
	change    chan struct{}
	slot      chan struct{}
	coreProbe func(context.Context) bool
}

// Start is called after the extension has verified ownership of its TUN.
// The gate serializes short mihomo registry operations with Start/Stop/reload.
func Start(dir string, gate *sync.Mutex, tun func(context.Context) bool) *Engine {
	return StartWithCoreProbe(dir, gate, tun, nil)
}

// StartWithCoreProbe adds an optional local controller liveness check. Callers
// without a separate controller keep the tunnel health policy unchanged.
func StartWithCoreProbe(dir string, gate *sync.Mutex, tun func(context.Context) bool,
	coreProbe func(context.Context) bool) *Engine {
	ctx, stop := context.WithCancel(context.Background())
	e := &Engine{ctx: ctx, stop: stop, gate: gate, dir: dir, tun: tun, coreProbe: coreProbe,
		target: readTarget(dir), change: make(chan struct{}, 1), slot: make(chan struct{}, 1)}
	e.network.Store(&network{Device: dialer.DefaultInterface.Load()})
	go e.run()
	return e
}

func (e *Engine) Stop() { e.stop() }

func (e *Engine) Reload() {
	select {
	case e.change <- struct{}{}:
	default:
	}
}

// Call is local to :vpn. No socket, provider, filesystem or lifecycle lock
// is touched on the ArkTS thread. Repeated carrier notifications coalesce.
func (e *Engine) Call(method, payload string) string {
	if e == nil || e.ctx.Err() != nil {
		return "{}"
	}
	switch method {
	case "planeNetwork":
		var n network
		if json.Unmarshal([]byte(payload), &n) != nil || n.Device != "" && !physicalDevice(n.Device) {
			return "{}"
		}
		old := e.network.Swap(&n)
		if old.Device != n.Device || old.ID != n.ID || !slices.Equal(old.DNS, n.DNS) {
			e.Reload()
		}
	case "planeHealth":
		if r := e.latest.Load(); r != nil {
			b, _ := json.Marshal(r)
			return string(b)
		}
	}
	return "{}"
}

// One observation per attempt, including a worker which ignores cancellation.
// Never put another stuck worker behind it. Late results have no consumer.
type outcome struct {
	reason   string
	elapsed  time.Duration
	selected string
}

func (e *Engine) attempt(ctx context.Context, level string, n network, finished chan<- outcome) {
	began := time.Now()
	ctx, cancel := context.WithTimeout(ctx, probeLimit)
	defer cancel()
	done := make(chan outcome, 1)
	var out outcome
	var checked atomic.Pointer[string] // only set after the live TUN passed
	select {
	case e.slot <- struct{}{}:
		go func() {
			var r outcome
			defer func() {
				if recover() != nil {
					r.reason = "worker_error"
				}
				<-e.slot
				done <- r
			}()
			r = e.check(ctx, level, n, &checked)
		}()
		select {
		case out = <-done:
		case <-ctx.Done():
		}
	default:
		out.reason = "worker_busy"
	}
	out.elapsed = time.Since(began)
	if ctx.Err() != nil || out.elapsed >= probeLimit {
		out.reason = "timeout"
		if name := checked.Load(); name != nil {
			out.selected = *name
		}
	}
	finished <- out
}

func (e *Engine) check(ctx context.Context, level string, n network, checked *atomic.Pointer[string]) outcome {
	if n.Device == "" {
		return outcome{reason: "no_carrier"}
	}
	if !e.gate.TryLock() {
		return outcome{reason: "config_busy"}
	}
	switching := level == "L2"
	var p C.Proxy
	r := func() string {
		defer e.gate.Unlock()
		if ctx.Err() != nil || e.ctx.Err() != nil || mt.Status() != mt.Running {
			return "config_busy"
		}
		if level == "L1" {
			if err := refreshBinding(n.Device, n.DNS); err != nil {
				return "binding"
			}
		} else if level == "initial" || level == "network" {
			if err := bindNetwork(n.Device, n.DNS); err != nil {
				return "binding"
			}
		}
		// OHOS checks the live TUN read loop and its DNS ingress. Other
		// builds can only verify whether the listener is active.
		if e.tun == nil && !listener.GetTunConf().Enable {
			return "tun"
		}
		if !switching {
			p = e.path.pin()
		} else if e.path.changed() {
			e.path.pinned = nil
			return "selection_changed"
		}
		return ""
	}()
	if r != "" {
		return outcome{reason: r}
	}
	if e.tun != nil && !e.tun(ctx) {
		return outcome{reason: "tun"}
	}
	if switching {
		switched := e.path.switchNode(ctx, e.gate, e.target.probe)
		if !e.gate.TryLock() {
			return outcome{reason: "config_busy"}
		}
		defer e.gate.Unlock()
		if ctx.Err() != nil || e.ctx.Err() != nil {
			return outcome{reason: "superseded"}
		}
		if e.path.changed() {
			e.path.pinned = nil
			return outcome{reason: "selection_changed"}
		}
		if !switched {
			return outcome{reason: "no_candidate"}
		}
		// The verified candidate must still be the committed path.
		return outcome{reason: "verified", selected: e.path.pinned.leaf.Name()}
	}
	if p == nil {
		return outcome{reason: "no_proxy"}
	}
	out := outcome{reason: "exit", selected: p.Name()}
	checked.Store(&out.selected)
	if e.target.probe(ctx, p) {
		out.reason = "verified"
	}
	if ctx.Err() == nil {
		if !e.gate.TryLock() {
			return outcome{reason: "config_busy"}
		}
		defer e.gate.Unlock()
		if e.ctx.Err() != nil || activePath(e.path.pinned) != e.path.pinned {
			return outcome{reason: "selection_changed"}
		}
	}
	return out
}

type machine struct {
	Report
	failures, coreFailures          int
	coreDead                        bool
	deadAt, holdUntil, rebuildAfter time.Time
	previousTX, previousRX          int64
	leaf                            string
	flows                           map[string]int64
	sampleTS                        int64
	lastReturn                      time.Time
}

func (m *journal) log(format string, args ...any) {
	m.eventID++
	if len(m.Events) == 16 {
		m.Events = m.Events[1:]
	}
	m.Events = append(m.Events, fmt.Sprintf("%d ", m.eventID)+fmt.Sprintf(format, args...))
}

func (m *machine) targetFailure() bool {
	return m.leaf != "" && (m.Reason == "exit" || m.Reason == "timeout")
}

// Totals include completed short connections. Only a growing receive counter
// on a real TUN connection through the selected leaf proves return traffic.
func (m *machine) sample() {
	s := statistic.DefaultManager
	tx, rx := s.Total()
	m.TX, m.RX = max(0, tx-m.previousTX), max(0, rx-m.previousRX)
	m.previousTX, m.previousRX = tx, rx
	m.Count = 0
	var returned bool
	var flows map[string]int64
	s.Range(func(t statistic.Tracker) bool {
		m.Count++
		if m.leaf == "" {
			return true
		}
		i := t.Info()
		if i == nil || i.Metadata == nil || i.Metadata.Type != C.TUN || len(i.Chain) == 0 || i.Chain[0] != m.leaf {
			return true
		}
		if flows == nil {
			flows = make(map[string]int64)
		}
		n := i.DownloadTotal.Load()
		prev, seen := m.flows[t.ID()]
		if n > prev && (seen || i.Start.UnixMilli() >= m.sampleTS) && i.UploadTotal.Load() > 0 {
			returned = true
		}
		flows[t.ID()] = n
		return true
	})
	m.flows = flows
	m.sampleTS = time.Now().UnixMilli()
	if returned && m.RX > 0 {
		m.lastReturn = time.Now()
		if m.targetFailure() {
			if m.State != "healthy" {
				m.log("forwarded -> healthy")
			}
			m.Healthy, m.State, m.Reason, m.failures, m.deadAt, m.Action = true, "healthy", "forwarded", 0, time.Time{}, ""
		}
	}
}

func (m *machine) publish(e *Engine) {
	prev := e.latest.Load()
	if e.ctx.Err() != nil {
		return
	}
	m.Seq++
	m.TS = time.Now().UnixMilli()
	r := m.Report
	r.Events = slices.Clone(r.Events)
	e.latest.CompareAndSwap(prev, &r) // Stop may already have detached prev.
}

// Mark the round before launching it without issuing a new heartbeat.
func (m *machine) begin(e *Engine, level string) bool {
	prev := e.latest.Load()
	if prev == nil || e.ctx.Err() != nil {
		return false
	}
	m.probing = level
	r := *prev
	r.probing = level
	return e.latest.CompareAndSwap(prev, &r)
}

func (m *machine) observeCore(reachable bool) bool {
	if m.coreDead {
		return true
	}
	if reachable {
		m.coreFailures = 0
		return false
	}
	m.coreFailures++
	m.log("core api fail consecutive=%d", m.coreFailures)
	if m.coreFailures < coreAPIFailureLimit {
		return false
	}
	m.coreDead = true
	m.State, m.Reason, m.Healthy, m.Action = "degraded", "core_api", false, "core_dead"
	m.DegradedAt = time.Now().UnixMilli()
	m.log("core api dead consecutive=%d action=core_dead", m.coreFailures)
	return true
}

// Healthy is the observation. State is debounced and drives both the UI and
// recovery. Heartbeats never count the same failed observation twice.
func (m *machine) complete(now time.Time, level string, out outcome) (string, time.Duration) {
	m.ProbeMS, m.Reason, m.Healthy = out.elapsed.Milliseconds(), out.reason, out.reason == "verified"
	m.Action = ""
	if m.leaf != out.selected {
		m.leaf, m.flows, m.lastReturn = out.selected, nil, time.Time{}
	}
	result := "fail"
	if m.Healthy {
		result = "ok"
	}
	m.log("probe %s level=%s reason=%s elapsed=%dms", result, level, m.Reason, m.ProbeMS)
	// An unavailable check service must not tear down a working TUN. Keep
	// the active probe failure in the journal, separate from flow evidence.
	if m.targetFailure() && now.Sub(m.lastReturn) <= 2*heartbeat {
		m.Healthy, m.Reason = true, "forwarded"
	}
	if m.Healthy {
		if !m.deadAt.IsZero() {
			m.log("%s -> healthy elapsed=%dms", level, now.Sub(m.deadAt).Milliseconds())
		}
		m.State, m.failures, m.deadAt = "healthy", 0, time.Time{}
		return "periodic", interval
	}
	if level == "recheck" {
		// A single observation, never a second recovery cycle.
		return "periodic", interval
	}
	if m.Reason == "selection_changed" {
		m.failures = 0
		return "confirm", 0
	}
	m.failures++
	if m.failures < 3 {
		if m.Reason == "config_busy" || m.Reason == "worker_busy" {
			return level, 500 * time.Millisecond
		}
		return "confirm", 500 * time.Millisecond
	}
	if m.State != "degraded" {
		m.State, m.deadAt, m.DegradedAt = "degraded", now, now.UnixMilli()
		m.log("dead reason=%s consecutive=%d", m.Reason, m.failures)
	}
	switch m.Reason {
	case "config_busy", "worker_busy":
		return level, heartbeat
	case "no_proxy", "no_carrier", "worker_error", "binding", "superseded":
		// No trustworthy negative signal about a node.
		return "periodic", interval
	}
	if now.Before(m.holdUntil) {
		return "periodic", m.holdUntil.Sub(now)
	}
	switch level {
	case "L1":
		m.log("L1 fail -> L2 elapsed=%dms", now.Sub(m.deadAt).Milliseconds())
		return "L2", 0
	case "L2":
		if now.Before(m.rebuildAfter) {
			m.log("L2 fail -> L3 deferred cooldown")
			return "periodic", interval
		}
		m.log("L2 fail -> L3 elapsed=%dms", now.Sub(m.deadAt).Milliseconds())
		m.Action = "L3"
		m.rebuildAfter = now.Add(cooldown)
		// If the extension vetoes L3, check the existing path once after
		// the decision expires. An accepted rebuild stops this engine.
		return "recheck", 2 * heartbeat
	default:
		m.log("dead -> L1 elapsed=%dms", now.Sub(m.deadAt).Milliseconds())
		return "L1", 0
	}
}

func (e *Engine) run() {
	m := machine{Report: Report{State: "verifying", Reason: "starting", journal: journal{Events: []string{}}}}
	m.previousTX, m.previousRX = statistic.DefaultManager.Total()
	m.sampleTS = time.Now().UnixMilli()
	stamp := filepath.Join(e.dir, "plane-rebuild.ms")
	if b, err := os.ReadFile(stamp); err == nil {
		if ts, err := strconv.ParseInt(string(b), 10, 64); err == nil && time.Since(time.UnixMilli(ts)) >= 0 {
			m.rebuildAfter = time.UnixMilli(ts).Add(cooldown)
		}
	}
	m.publish(e)
	tick := time.NewTicker(heartbeat)
	defer tick.Stop()
	due := time.NewTimer(0)
	defer due.Stop()
	level := "initial"
	var finished chan outcome
	var cancel context.CancelFunc
	var lastMove time.Time
	n := *e.network.Load()
	defer func() {
		// The standard log can block. Keep it on the scheduler, independent
		// of the owner's final journal and native teardown.
		if finished != nil {
			cancel()
			log.Printf("[plane] probe fail level=%s reason=stopped", level)
		}
	}()
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-e.change:
			if finished != nil {
				cancel()
				finished = nil
				m.probing = ""
				m.log("probe fail level=%s reason=superseded", level)
			}
			next := *e.network.Load()
			if n.Device != next.Device || n.ID != next.ID {
				if time.Since(lastMove) < 10*time.Second {
					m.holdUntil = time.Now().Add(10 * time.Second)
				}
				lastMove = time.Now()
			}
			n = next
			if m.coreDead {
				m.Action = "core_dead"
				m.publish(e)
				continue
			}
			m.Action, m.failures = "", 0
			m.leaf, m.flows, m.lastReturn = "", nil, time.Time{}
			m.sampleTS = time.Now().UnixMilli()
			m.publish(e)
			level = "network"
			due.Reset(150 * time.Millisecond)
		case <-tick.C:
			m.sample()
			if e.coreProbe != nil && !m.coreDead {
				ctx, stopProbe := context.WithTimeout(e.ctx, coreAPIProbeLimit)
				reachable := e.coreProbe(ctx)
				stopProbe()
				if e.ctx.Err() != nil {
					return
				}
				if !reachable && m.observeCore(false) && finished != nil {
					cancel()
					finished = nil
					m.probing = ""
					m.log("probe fail level=%s reason=core_api", level)
				}
				if reachable {
					m.observeCore(true)
				}
			}
			if m.coreDead {
				m.Action = "core_dead"
			}
			m.publish(e)
			if m.coreDead {
				m.Action = ""
			}
		case <-due.C:
			if m.coreDead {
				continue
			}
			if !m.begin(e, level) {
				return
			}
			ctx, stop := context.WithCancel(e.ctx)
			cancel = stop
			finished = make(chan outcome, 1)
			go e.attempt(ctx, level, n, finished)
		case out := <-finished:
			cancel()
			if e.ctx.Err() != nil {
				return
			}
			finished = nil
			m.probing = ""
			var delay time.Duration
			level, delay = m.complete(time.Now(), level, out)
			if m.Action == "L3" {
				if err := os.WriteFile(stamp, []byte(strconv.FormatInt(time.Now().UnixMilli(), 10)), 0600); err != nil {
					m.Action = ""
					m.log("L3 deferred cooldown_write_failed")
				}
			}
			m.publish(e)
			if m.Action == "L3" {
				// Keep this immutable snapshot for a full polling window. A
				// later heartbeat must never reissue a rejected decision.
				m.Action = ""
				tick.Reset(heartbeat)
			}
			due.Reset(delay)
		}
	}
}
