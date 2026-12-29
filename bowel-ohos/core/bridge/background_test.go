package bridge

import (
	"slices"
	"testing"
	"time"

	"github.com/oboo/moho/internal/monitor"
	"github.com/oboo/moho/internal/routes"
	"github.com/oboo/moho/internal/speed"
)

func TestHiddenHeartbeatDoesNoWork(t *testing.T) {
	x, f := speedBridge(t)
	x.mon = monitor.New("")
	f.mu.Lock()
	f.now = f.b
	f.mu.Unlock()
	if err := x.refresh(t.Context()); err != nil {
		t.Fatal(err)
	}
	events := &tickCapture{events: map[string]string{}}
	x.sink = events
	x.hidden = true

	for _, n := range []int{1, 4, 5, 30, 60} {
		x.heartbeat(n)
	}
	time.Sleep(200 * time.Millisecond)
	if len(events.events) != 0 {
		t.Fatalf("hidden heartbeat emitted %v, want nothing", events.events)
	}
	if got := f.asked(); len(got) != 0 {
		t.Fatalf("hidden heartbeat ran node tests: %+v", got)
	}
	x.hidden = false
	x.heartbeat(4)
	if events.events["tick"] == "" {
		t.Fatal("visible heartbeat did not tick")
	}
}

func TestHiddenViewingDoesNotTestFixedNode(t *testing.T) {
	x, f := speedBridge(t)
	f.mu.Lock()
	f.now = f.b
	f.mu.Unlock()
	if err := x.refresh(t.Context()); err != nil {
		t.Fatal(err)
	}
	x.setViewing([]shownNode{{Node: f.a, Route: routes.Default}}, routes.Default, false)
	if got := f.settle(t, 0); len(got) != 0 {
		t.Fatalf("hidden viewing ran node tests: %+v", got)
	}
}

func TestReturningToFrontRefreshesAndTestsAgain(t *testing.T) {
	x, f := speedBridge(t)
	events := &tickCapture{events: map[string]string{}}
	x.sink = events
	x.setViewing(nil, "", false)
	f.mu.Lock()
	f.now = f.b
	f.mu.Unlock()

	x.setViewing(nil, "", true)
	if events.events["view"] == "" {
		t.Fatal("returning to front did not refresh and push the view")
	}
	want := []speed.Target{{Node: f.b, URL: mainOf(x, routes.Default)}}
	if got := f.settle(t, 1); !slices.Equal(got, want) {
		t.Fatalf("returning to front asked for %+v, want %+v", got, want)
	}
}
