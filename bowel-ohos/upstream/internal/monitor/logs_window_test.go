package monitor

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/oboo/moho/internal/mihomo"
)

func TestLogsDeltaWindow(t *testing.T) {
	m := New("")
	initial := m.LogsDelta("", 0)
	if initial.ID == "" || !initial.Reset || initial.First != 1 || initial.Last != 0 || len(initial.Logs) != 0 {
		t.Fatalf("initial window = %+v", initial)
	}
	for i := range maxLogs {
		m.Feed(mihomo.Log{Type: "info", Payload: fmt.Sprint(i + 1)})
	}
	full := m.LogsDelta(initial.ID, 0)
	if full.Reset || full.First != 1 || full.Last != maxLogs || len(full.Logs) != maxLogs {
		t.Fatalf("full window: first=%d last=%d count=%d reset=%v", full.First, full.Last, len(full.Logs), full.Reset)
	}
	for i, line := range full.Logs {
		if line.Seq != int64(i+1) || line.Text != fmt.Sprint(i+1) {
			t.Fatalf("line %d = %+v", i, line)
		}
	}
	full.Logs[0].Text = "changed by caller"
	if m.Logs(0)[0].Text == "changed by caller" {
		t.Fatal("window aliases monitor storage")
	}
	unchanged := m.LogsDelta(full.ID, full.Last)
	if unchanged.Reset || len(unchanged.Logs) != 0 || unchanged.First != full.First || unchanged.Last != full.Last {
		t.Fatalf("unchanged window = %+v", unchanged)
	}
	m.Feed(mihomo.Log{Type: "warning", Payload: "new"})
	next := m.LogsDelta(full.ID, full.Last)
	if next.Reset || next.First != 2 || next.Last != maxLogs+1 || len(next.Logs) != 1 || next.Logs[0].Text != "new" {
		t.Fatalf("append window = %+v", next)
	}
	for _, cursor := range []struct {
		id    string
		after int64
	}{{full.ID, 0}, {full.ID, next.Last + 1}, {"other-monitor", next.Last}, {full.ID, -1}} {
		reset := m.LogsDelta(cursor.id, cursor.after)
		if !reset.Reset || reset.First != 2 || reset.Last != next.Last || len(reset.Logs) != maxLogs {
			t.Fatalf("cursor %+v did not reset to retained window: first=%d last=%d count=%d reset=%v", cursor, reset.First, reset.Last, len(reset.Logs), reset.Reset)
		}
	}
	m.ClearLogs()
	m.ClearLogs()
	cleared := m.LogsDelta(full.ID, next.Last)
	if cleared.Reset || cleared.First != next.Last+1 || cleared.Last != next.Last || len(cleared.Logs) != 0 {
		t.Fatalf("cleared window = %+v", cleared)
	}
	m.Feed(mihomo.Log{Type: "info", Payload: "after clear"})
	after := m.LogsDelta(full.ID, next.Last)
	if after.Reset || after.First != next.Last+1 || after.Last != next.Last+1 || len(after.Logs) != 1 {
		t.Fatalf("post-clear window = %+v", after)
	}
	replacement := New("").LogsDelta(full.ID, after.Last)
	if replacement.ID == full.ID || !replacement.Reset || replacement.First != 1 || replacement.Last != 0 {
		t.Fatalf("replacement window = %+v", replacement)
	}
}

func TestLogsDeltaConcurrentSnapshots(t *testing.T) {
	m := New("")
	var writers sync.WaitGroup
	writers.Add(1)
	go func() {
		defer writers.Done()
		for i := range 5000 {
			m.Feed(mihomo.Log{Type: "info", Payload: "concurrent"})
			if i%37 == 0 {
				m.ClearLogs()
			}
		}
	}()
	id, cursor := "", int64(0)
	for range 3000 {
		window := m.LogsDelta(id, cursor)
		after := cursor
		if window.Reset {
			after = window.First - 1
		}
		if window.ID == "" || window.First > window.Last+1 || len(window.Logs) != int(window.Last-after) {
			t.Fatalf("inconsistent window: first=%d last=%d cursor=%d count=%d", window.First, window.Last, after, len(window.Logs))
		}
		for i, line := range window.Logs {
			if line.Seq != after+int64(i)+1 {
				t.Fatalf("noncontiguous snapshot: index=%d seq=%d after=%d", i, line.Seq, after)
			}
		}
		id, cursor = window.ID, window.Last
	}
	writers.Wait()
}

func TestLogsDeltaRunRetainsCursor(t *testing.T) {
	m := New("")
	m.Feed(mihomo.Log{Type: "info", Payload: "before run"})
	before := m.LogsDelta("", 0)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"connections":[]}`))
	}))
	defer srv.Close()
	client := mihomo.NewTCP(strings.TrimPrefix(srv.URL, "http://"), "")
	for range 2 {
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		m.RunFed(ctx, client)
		after := m.LogsDelta(before.ID, before.Last)
		if after.Reset || after.ID != before.ID || after.First != before.First || after.Last != before.Last || len(after.Logs) != 0 {
			t.Fatalf("Run changed log identity: %+v", after)
		}
	}
}

func TestActivityLogsExpireWithoutNewEntries(t *testing.T) {
	m := New("")
	now := time.Date(2026, 12, 12, 9, 0, 0, 0, time.UTC)
	for i, at := range []time.Time{now.Add(-16 * time.Minute), now.Add(-activityLogAge), now.Add(-activityLogAge).Add(time.Millisecond), now.Add(-time.Minute)} {
		m.addLog(mihomo.Log{Type: "warning", Payload: fmt.Sprint(i + 1)}, at)
	}
	initial := m.ActivityLogsDelta("", 0, now)
	if !initial.Reset || initial.First != 3 || initial.Last != 4 || len(initial.Logs) != 2 || initial.ExpiresAt != now.Add(time.Millisecond).UnixMilli() {
		t.Fatalf("initial activity window = %+v", initial)
	}
	unchanged := m.ActivityLogsDelta(initial.ID, initial.Last, now)
	if unchanged.Reset || len(unchanged.Logs) != 0 || unchanged.First != 3 || unchanged.ExpiresAt != initial.ExpiresAt {
		t.Fatalf("unchanged activity window = %+v", unchanged)
	}
	expired := m.ActivityLogsDelta(initial.ID, initial.Last, now.Add(time.Millisecond))
	if expired.Reset || expired.First != 4 || expired.Last != 4 || len(expired.Logs) != 0 || expired.ExpiresAt != now.Add(14*time.Minute).UnixMilli() {
		t.Fatalf("first expiry without new logs = %+v", expired)
	}
	empty := m.ActivityLogsDelta(initial.ID, initial.Last, now.Add(14*time.Minute))
	if empty.Reset || empty.First != 5 || empty.Last != 4 || len(empty.Logs) != 0 || empty.ExpiresAt != 0 {
		t.Fatalf("all expired = %+v", empty)
	}
	if len(m.Logs(0)) != 4 || len(m.LogsDelta("", 0).Logs) != 4 {
		t.Fatal("activity expiry removed diagnostic source logs")
	}
	m.addLog(mihomo.Log{Type: "error", Payload: "new error"}, now.Add(14*time.Minute))
	fresh := m.ActivityLogsDelta(initial.ID, initial.Last, now.Add(14*time.Minute))
	if fresh.Reset || fresh.First != 5 || fresh.Last != 5 || len(fresh.Logs) != 1 || fresh.Logs[0].Text != "new error" {
		t.Fatalf("new log after expiry = %+v", fresh)
	}
}

func TestActivityLogsCountLimitKeepsDiagnosticWindow(t *testing.T) {
	m := New("")
	now := time.Now()
	for i := range maxLogs {
		m.addLog(mihomo.Log{Type: "warning", Payload: fmt.Sprint(i)}, now.Add(-time.Duration(maxLogs-i)*time.Millisecond))
	}
	activity := m.ActivityLogsDelta("", 0, now)
	if !activity.Reset || activity.First != maxLogs-maxActivityLogs+1 || activity.Last != maxLogs || len(activity.Logs) != maxActivityLogs {
		t.Fatalf("activity count limit: first=%d last=%d count=%d", activity.First, activity.Last, len(activity.Logs))
	}
	if len(m.Logs(0)) != maxLogs || len(m.LogsDelta("", 0).Logs) != maxLogs {
		t.Fatal("activity count limit reduced diagnostic source logs")
	}
	m.addLog(mihomo.Log{Type: "info", Payload: "latest"}, now)
	appendOnly := m.ActivityLogsDelta(activity.ID, activity.Last, now)
	if appendOnly.Reset || appendOnly.First != activity.First+1 || len(appendOnly.Logs) != 1 || appendOnly.Logs[0].Text != "latest" {
		t.Fatalf("activity append = %+v", appendOnly)
	}
	m.ClearLogs()
	cleared := m.ActivityLogsDelta(activity.ID, appendOnly.Last, now)
	if cleared.First != appendOnly.Last+1 || len(cleared.Logs) != 0 || cleared.ExpiresAt != 0 || len(m.Logs(0)) != 0 {
		t.Fatalf("manual clear = %+v", cleared)
	}
}

func BenchmarkLogsDeltaUnchanged(b *testing.B) {
	m := New("")
	for range maxLogs {
		m.Feed(mihomo.Log{Type: "info", Payload: "benchmark"})
	}
	window := m.LogsDelta("", 0)
	b.ReportAllocs()
	b.ResetTimer()
	for b.Loop() {
		_ = m.LogsDelta(window.ID, window.Last)
	}
}
