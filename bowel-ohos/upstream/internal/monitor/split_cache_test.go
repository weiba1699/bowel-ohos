package monitor

import (
	"fmt"
	"testing"
	"time"

	"github.com/oboo/moho/internal/mihomo"
)

var splitBenchmarkResult Split

// The previous implementation, retained only to compare cached results.
func scanSplit(m *Monitor) Split {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out Split
	for _, t := range m.active {
		if len(t.Chains) == 0 || t.Chains[0] == "DIRECT" {
			out.DirectDown += t.DownRate
			out.DirectUp += t.UpRate
		} else {
			out.ProxyDown += t.DownRate
			out.ProxyUp += t.UpRate
		}
	}
	return out
}

func TestCachedSplitTracksPollingAndResets(t *testing.T) {
	m := New("")
	now := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	check := func(want Split) {
		t.Helper()
		if got := m.Split(); got != want || got != scanSplit(m) {
			t.Fatalf("cached split = %+v; want %+v; scan %+v", got, want, scanSplit(m))
		}
	}
	check(Split{})
	s := mihomo.Snapshot{Connections: []mihomo.Connection{
		fakeConn("direct", 1000, 100, now, "DIRECT", "Route"),
		fakeConn("proxy", 2000, 200, now, "synthetic-node", "Proxy"),
		fakeConn("unnamed", 3000, 300, now),
	}}
	m.apply(s, now)
	check(Split{})
	for i := range s.Connections {
		s.Connections[i].Download += int64(100 * (i + 1))
		s.Connections[i].Upload += int64(10 * (i + 1))
	}
	m.apply(s, now.Add(time.Second))
	check(Split{DirectDown: 400, DirectUp: 40, ProxyDown: 200, ProxyUp: 20})
	// A route's latest outbound can change without replacing its connection.
	s.Connections[0].Chains = []string{"synthetic-node", "Route"}
	s.Connections[1].Chains = []string{"DIRECT", "Proxy"}
	for i := range s.Connections {
		s.Connections[i].Download += int64(100 * (i + 1))
		s.Connections[i].Upload += int64(10 * (i + 1))
	}
	m.apply(s, now.Add(2*time.Second))
	check(Split{DirectDown: 500, DirectUp: 50, ProxyDown: 100, ProxyUp: 10})
	m.ClearLogs()
	check(Split{DirectDown: 500, DirectUp: 50, ProxyDown: 100, ProxyUp: 10})
	m.pollFailed()
	check(Split{})
	for i := range s.Connections {
		s.Connections[i].Download += 200
		s.Connections[i].Upload += 20
	}
	m.apply(s, now.Add(3*time.Second))
	check(Split{DirectDown: 400, DirectUp: 40, ProxyDown: 200, ProxyUp: 20})
	// Ended connections disappear from the cached aggregate in the same poll.
	s.Connections = s.Connections[:1]
	s.Connections[0].Download += 300
	s.Connections[0].Upload += 30
	m.apply(s, now.Add(4*time.Second))
	check(Split{ProxyDown: 300, ProxyUp: 30})
	m.stop(now.Add(5 * time.Second))
	check(Split{})
	m.apply(s, now.Add(6*time.Second))
	check(Split{})
	m.apply(mihomo.Snapshot{}, now.Add(7*time.Second))
	check(Split{})
}

func TestCachedSplitMatchesScanAcrossSnapshots(t *testing.T) {
	m := New("")
	now := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	for step := range 25 {
		var snapshot mihomo.Snapshot
		for i := range 1000 {
			if (i+step)%7 == 0 {
				continue
			}
			chains := []string{"synthetic-node", "Proxy"}
			if (i+step)%3 == 0 {
				chains = []string{"DIRECT", "Route"}
			}
			if (i+step)%11 == 0 {
				chains = nil
			}
			snapshot.Connections = append(snapshot.Connections, fakeConn(fmt.Sprint(i), int64((step+1)*(i+1)), int64((step+1)*10), now, chains...))
		}
		m.apply(snapshot, now.Add(time.Duration(step)*time.Second))
		if got, want := m.Split(), scanSplit(m); got != want {
			t.Fatalf("snapshot %d: cached %+v; scan %+v", step, got, want)
		}
	}
}

func BenchmarkSplit(b *testing.B) {
	for _, count := range []int{0, 100, 1000} {
		b.Run(fmt.Sprintf("%d_active", count), func(b *testing.B) {
			m := New("")
			now := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
			s := mihomo.Snapshot{Connections: make([]mihomo.Connection, count)}
			for i := range s.Connections {
				chains := []string{"synthetic-node", "Proxy"}
				if i%2 == 0 {
					chains = []string{"DIRECT", "Route"}
				}
				s.Connections[i] = fakeConn(fmt.Sprint(i), 1000, 100, now, chains...)
			}
			m.apply(s, now)
			for i := range s.Connections {
				s.Connections[i].Download += 1000
				s.Connections[i].Upload += 100
			}
			m.apply(s, now.Add(time.Second))
			for _, cached := range []bool{false, true} {
				b.Run(fmt.Sprintf("cached=%v", cached), func(b *testing.B) {
					b.ReportAllocs()
					for b.Loop() {
						if cached {
							splitBenchmarkResult = m.Split()
						} else {
							splitBenchmarkResult = scanSplit(m)
						}
					}
				})
			}
		})
	}
}
