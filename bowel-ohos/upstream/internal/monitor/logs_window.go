package monitor

import "time"

const (
	maxActivityLogs = 300
	activityLogAge  = 15 * time.Minute
)

// LogWindow describes one retained window and the lines after a client's cursor.
// ID changes with the Monitor; a Run restart keeps both the ID and sequence.
type LogWindow struct {
	ID          string
	First, Last int64
	ExpiresAt   int64 // oldest activity row's expiry, epoch milliseconds; zero for full/empty windows
	Reset       bool
	Logs        []Log
}

// LogsDelta snapshots the cursor, retention boundary and lines under one lock.
// An empty window starts at Last+1, including after ClearLogs; seq never rewinds.
func (m *Monitor) LogsDelta(id string, after int64) LogWindow {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.logWindow(m.logs.Len(), id, after)
}

// ActivityLogsDelta limits the ordinary page without removing diagnostic logs.
func (m *Monitor) ActivityLogsDelta(id string, after int64, now time.Time) LogWindow {
	m.mu.Lock()
	defer m.mu.Unlock()
	cutoff := now.Add(-activityLogAge)
	// Keep a contiguous suffix so the shared incremental cursor stays valid.
	n := 0
	for n < min(m.logs.Len(), maxActivityLogs) && m.logs.At(m.logs.Len()-1-n).Time.After(cutoff) {
		n++
	}
	out := m.logWindow(n, id, after)
	if n > 0 {
		out.ExpiresAt = m.logs.At(m.logs.Len() - n).Time.Add(activityLogAge).UnixMilli()
	}
	return out
}

// logWindow is called with mu held. Sequence numbers remain contiguous across wraps.
func (m *Monitor) logWindow(n int, id string, after int64) LogWindow {
	out := LogWindow{ID: m.logID, First: m.seq - int64(n) + 1, Last: m.seq}
	out.Reset = id != out.ID || after < out.First-1 || after > out.Last
	if out.Reset {
		after = out.First - 1
	}
	out.Logs = m.logs.Last(int(out.Last - after))
	return out
}
