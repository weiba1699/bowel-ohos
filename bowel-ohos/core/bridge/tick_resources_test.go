package bridge

import (
	"encoding/json"
	"fmt"
	"testing"

	"github.com/oboo/moho/internal/mihomo"
	"github.com/oboo/moho/internal/monitor"
)

type tickCapture struct {
	events map[string]string
}

func (s *tickCapture) Emit(name, payload string) { s.events[name] = payload }

func BenchmarkTickConnectionPayload(b *testing.B) {
	dir := b.TempDir()
	set, err := openSettings(dir)
	if err != nil {
		b.Fatal(err)
	}
	client := mihomo.NewUnix("unused")
	for _, hidden := range []bool{false, true} {
		b.Run(fmt.Sprintf("hidden=%v", hidden), func(b *testing.B) {
			x := &bridge{dir: dir, set: set, mon: monitor.New(""), sink: discard{}, wantConns: true, hidden: hidden, client: client}
			for i := range 300 {
				x.mon.Feed(mihomo.Log{Type: "warning", Payload: fmt.Sprintf("[TCP] dial DIRECT 127.0.0.1:%d --> sample.example:443 error: timed out", 10000+i)})
			}
			x.tick()
			b.ReportAllocs()
			b.ResetTimer()
			for b.Loop() {
				x.tick()
			}
		})
	}
}

func TestHiddenTickSkipsConnectionCopies(t *testing.T) {
	dir := t.TempDir()
	set, err := openSettings(dir)
	if err != nil {
		t.Fatal(err)
	}
	sink := &tickCapture{events: map[string]string{}}
	x := &bridge{dir: dir, set: set, mon: monitor.New(""), sink: sink, wantConns: true}
	x.mon.Feed(mihomo.Log{Type: "warning", Payload: "[TCP] dial DIRECT 127.0.0.1:50000 --> sample.example:443 error: timed out"})
	if len(x.mon.Conns()) != 1 {
		t.Fatal("fixture failed to collect connection")
	}
	x.tick()
	if _, found := sink.events["conns"]; !found {
		t.Fatal("visible tick omitted connections")
	}
	var shown []connData
	if err := json.Unmarshal([]byte(sink.events["conns"]), &shown); err != nil || len(shown) != 1 {
		t.Fatalf("visible connections = %q, %v", sink.events["conns"], err)
	}
	for range 6 {
		sink.events = map[string]string{}
		x.tick()
		if _, found := sink.events["conns"]; found || sink.events["tick"] == "" {
			t.Fatal("stable off should only send counters")
		}
	}
	x.hidden = true
	sink.events = map[string]string{}
	x.tick()
	if _, found := sink.events["conns"]; found {
		t.Fatal("hidden tick serialized UI connections")
	}
	if _, found := sink.events["tick"]; !found {
		t.Fatal("hidden tick removed the normal state heartbeat")
	}
	if !x.wantConns || len(x.mon.Conns()) != 1 {
		t.Fatal("hiding UI changed monitoring or its subscription")
	}
	x.hidden = false
	sink.events = map[string]string{}
	x.tick()
	if _, found := sink.events["conns"]; !found {
		t.Fatal("connections did not resume when visible")
	}
}
