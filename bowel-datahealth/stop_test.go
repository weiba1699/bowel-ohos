package health

import (
	"bytes"
	"context"
	"encoding/json"
	"log"
	"slices"
	"strings"
	"testing"
	"time"
)

func readFinal(t *testing.T, plane *Plane) Report {
	t.Helper()
	raw := plane.Call("planeFinal", "{}")
	var r Report
	var keys map[string]json.RawMessage
	if json.Unmarshal([]byte(raw), &keys) != nil || len(keys) != 2 || json.Unmarshal([]byte(raw), &r) != nil || r.Seq == 0 || len(r.Events) == 0 {
		t.Fatalf("expected only seq and events, got %s", raw)
	}
	if plane.Load() != nil || plane.Call("planeHealth", "{}") != "{}" || plane.Call("planeFinal", "{}") != "{}" {
		t.Fatal("retained live state or replayed a final journal")
	}
	return r
}

func TestStopTerminal(t *testing.T) {
	e, _, _ := fixtureEngine(t)
	var plane Plane
	plane.Store(e)
	var buf bytes.Buffer
	defer log.SetOutput(log.Writer())
	log.SetOutput(&buf)
	entered, done, drained := make(chan struct{}), make(chan struct{}), make(chan struct{})
	e.tun = func(ctx context.Context) bool {
		close(entered)
		<-ctx.Done()
		close(drained)
		return false
	}
	go func() { defer close(done); e.run() }()
	select {
	case <-entered:
	case <-time.After(time.Second):
		t.Fatal("probe not started")
	}
	if plane.Call("planeFinal", "{}") != "{}" {
		t.Fatal("live journal consumed")
	}
	plane.Stop()
	plane.Stop()
	final := readFinal(t, &plane)
	<-drained
	<-done
	const terminal = "probe fail level=initial reason=stopped"
	if strings.Count(buf.String(), terminal) != 1 || e.Call("planeHealth", "{}") != "{}" || !slices.Equal(final.Events, []string{"1 " + terminal}) {
		t.Fatal("stop did not terminate the in-flight probe exactly once", final.Events)
	}
}

func TestStopUnreadResult(t *testing.T) {
	var plane Plane
	for _, down := range []bool{false, true} {
		e, a, _ := fixtureEngine(t)
		a.down.Store(down)
		plane.Store(e)
		done := make(chan struct{})
		go func() { defer close(done); e.run() }()
		deadline := time.Now().Add(2 * time.Second)
		for {
			r := e.latest.Load()
			if r != nil && len(r.Events) > 0 {
				break
			}
			if time.Now().After(deadline) {
				plane.Stop()
				<-done
				t.Fatal("probe did not finish")
			}
			time.Sleep(time.Millisecond)
		}
		plane.Stop()
		final := readFinal(t, &plane)
		<-done
		want := "1 probe ok level=initial reason=verified"
		if down {
			want = "1 probe fail level=initial reason=exit"
		}
		if len(final.Events) != 1 || !strings.HasPrefix(final.Events[0], want) {
			t.Fatal(final.Events)
		}
	}
}

type blockedStopLog struct {
	entered chan struct{}
	release chan struct{}
}

func (w blockedStopLog) Write(p []byte) (int, error) {
	if bytes.Contains(p, []byte("reason=stopped")) {
		close(w.entered)
		<-w.release
	}
	return len(p), nil
}

func TestStopWithoutWaitingForWorker(t *testing.T) {
	e, _, _ := fixtureEngine(t)
	var plane Plane
	plane.Store(e)
	entered, release, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
	e.tun = func(context.Context) bool {
		close(entered)
		<-release // Ignore cancellation while the lifecycle lock is held.
		return false
	}
	go func() { defer close(done); e.run() }()
	select {
	case <-entered:
	case <-time.After(time.Second):
		close(release)
		t.Fatal("probe not started")
	}
	e.gate.Lock()
	defer e.gate.Unlock()
	defer close(release)
	w := blockedStopLog{make(chan struct{}), make(chan struct{})}
	defer log.SetOutput(log.Writer())
	log.SetOutput(w)
	defer func() { close(w.release); <-done }()
	stopped := make(chan struct{})
	go func() { plane.Stop(); close(stopped) }()
	select {
	case <-stopped:
	case <-time.After(500 * time.Millisecond):
		t.Fatal("shutdown waited for the worker or the lifecycle lock")
	}
	select {
	case <-w.entered:
	case <-time.After(time.Second):
		t.Fatal("standard log was not exercised")
	}
	final := readFinal(t, &plane)
	if !slices.Equal(final.Events, []string{"1 probe fail level=initial reason=stopped"}) {
		t.Fatal(final.Events)
	}
}

func TestStopRacesCompletion(t *testing.T) {
	e, _, _ := fixtureEngine(t)
	var plane Plane
	plane.Store(e)
	entered, release, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
	e.tun = func(context.Context) bool { close(entered); <-release; return false }
	go func() { defer close(done); e.run() }()
	select {
	case <-entered:
	case <-time.After(time.Second):
		t.Fatal("probe not started")
	}
	stopped := make(chan struct{})
	go func() { <-release; plane.Stop(); close(stopped) }()
	close(release)
	<-stopped
	<-done
	final := readFinal(t, &plane)
	if len(final.Events) != 1 || !(strings.Contains(final.Events[0], "reason=stopped") || strings.Contains(final.Events[0], "reason=tun")) {
		t.Fatal(final.Events)
	}
}

func TestStopDuringHeartbeat(t *testing.T) {
	e, _, _ := fixtureEngine(t)
	var plane Plane
	plane.Store(e)
	m := machine{}
	for i := 0; i < 16; i++ {
		m.log("probe ok level=periodic reason=verified")
	}
	m.publish(e)
	before := plane.Call("planeHealth", "{}")
	if !m.begin(e, "periodic") || plane.Call("planeHealth", "{}") != before {
		t.Fatal("starting a probe emitted a heartbeat")
	}
	m.publish(e) // the scheduled heartbeat must retain the in-flight marker
	last := e.latest.Load()
	plane.Stop()
	m.publish(e) // simulate a late scheduler publish
	final := readFinal(t, &plane)
	if final.Seq != last.Seq+1 || len(final.Events) != 16 || !slices.Equal(last.Events[1:], final.Events[:15]) || final.Events[15] != "17 probe fail level=periodic reason=stopped" || e.latest.Load() != nil {
		t.Fatal("lost in-flight round or republished late data", final.Events)
	}
}

func TestFinalWindowAcrossRestart(t *testing.T) {
	var plane Plane
	for i := 0; i < 2; i++ {
		e, _, _ := fixtureEngine(t)
		plane.Store(e)
		if s := plane.Call("planeFinal", "{}"); s != "{}" {
			t.Fatal("previous journal survived restart", s)
		}
		m := machine{}
		for j := 0; j < 20; j++ {
			m.log("probe ok instance=%d", i)
		}
		m.Action = "L3"
		m.publish(e)
		plane.Stop()
	}
	final := readFinal(t, &plane)
	if len(final.Events) != 16 || final.Events[0] != "5 probe ok instance=1" || final.Events[15] != "20 probe ok instance=1" {
		t.Fatal(final.Events)
	}
}
