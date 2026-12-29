package bridge

import (
	"encoding/json"
	"testing"

	"github.com/oboo/moho/internal/mihomo"
	"github.com/oboo/moho/internal/monitor"
)

func TestActivityLogLimitLeavesFullCallIntact(t *testing.T) {
	x := &bridge{mon: monitor.New("")}
	for range 600 {
		x.mon.Feed(mihomo.Log{Type: "warning", Payload: "repeated error"})
	}
	activity := x.logsDelta("", 0)
	if len(activity.Logs) != 300 || activity.First != 301 || activity.Last != 600 || activity.ExpiresAt <= 0 {
		t.Fatalf("activity window: first=%d last=%d count=%d expiry=%d", activity.First, activity.Last, len(activity.Logs), activity.ExpiresAt)
	}
	if got := x.logs(); len(got) != 500 || got[0].Text != "repeated error" {
		t.Fatalf("full diagnostic logs = %d entries", len(got))
	}
}

func TestLogsDeltaCallKeepsFullLogsContract(t *testing.T) {
	bMu.Lock()
	previous := b
	x := &bridge{mon: monitor.New("")}
	b = x
	bMu.Unlock()
	t.Cleanup(func() {
		bMu.Lock()
		b = previous
		bMu.Unlock()
	})
	for _, line := range []mihomo.Log{{Type: "info", Payload: "first"}, {Type: "warning", Payload: "second"}} {
		x.mon.Feed(line)
	}
	full, err := Call("logs", "{}")
	if err != nil {
		t.Fatal(err)
	}
	var original []map[string]any
	if err := json.Unmarshal([]byte(full), &original); err != nil || len(original) != 2 {
		t.Fatalf("full logs = %q, %v", full, err)
	}
	if original[0]["text"] != "second" || original[0]["level"] != "warn" || original[1]["text"] != "first" {
		t.Fatalf("full logs changed order or level: %s", full)
	}
	if _, found := original[0]["seq"]; found {
		t.Fatal("legacy logs acquired a sequence field")
	}
	read := func(payload string) logsDeltaData {
		t.Helper()
		out, err := Call("logsDelta", payload)
		if err != nil {
			t.Fatal(err)
		}
		var delta logsDeltaData
		if err := json.Unmarshal([]byte(out), &delta); err != nil {
			t.Fatal(err)
		}
		if delta.Logs == nil {
			t.Fatal("delta logs must encode as an array")
		}
		return delta
	}
	initial := read("{}")
	if !initial.Reset || initial.First != 1 || initial.Last != 2 || len(initial.Logs) != 2 || initial.Logs[0].Seq != 2 || initial.Logs[0].Text != "second" {
		t.Fatalf("initial = %+v", initial)
	}
	payload, _ := json.Marshal(map[string]any{"id": initial.ID, "after": initial.Last})
	unchanged := read(string(payload))
	if unchanged.Reset || len(unchanged.Logs) != 0 || unchanged.Last != 2 {
		t.Fatalf("unchanged = %+v", unchanged)
	}
	x.mon.Feed(mihomo.Log{Type: "error", Payload: "third"})
	appendOnly := read(string(payload))
	if appendOnly.Reset || len(appendOnly.Logs) != 1 || appendOnly.Logs[0].Seq != 3 || appendOnly.Logs[0].Level != "warn" {
		t.Fatalf("append = %+v", appendOnly)
	}
	if out, err := Call("clearLogs", "{}"); err != nil || out != "true" {
		t.Fatalf("clear = %q, %v", out, err)
	}
	cleared := read(string(payload))
	if !cleared.Reset || cleared.First != 4 || cleared.Last != 3 || len(cleared.Logs) != 0 {
		t.Fatalf("clear window = %+v", cleared)
	}
	if out, err := Call("logs", "{}"); err != nil || out != "[]" {
		t.Fatalf("legacy logs after clear = %q, %v", out, err)
	}
	x.mon = monitor.New("")
	replaced := read(string(payload))
	if !replaced.Reset || replaced.ID == initial.ID || replaced.Last != 0 {
		t.Fatalf("replaced = %+v", replaced)
	}
}
