package mihomo

// LogLimit bounds the actual storage of both the controller log and the
// manager's text log. Callers hold their own lock while accessing the ring.
const LogLimit = 500

type LogRing[T any] struct {
	entries []T
	first   int
}

func (r *LogRing[T]) Add(v T) {
	if r.entries == nil {
		r.entries = make([]T, 0, LogLimit)
	}
	if len(r.entries) < LogLimit {
		r.entries = append(r.entries, v)
		return
	}
	r.entries[r.first] = v
	r.first = (r.first + 1) % LogLimit
}

func (r *LogRing[T]) Len() int { return len(r.entries) }

// At indexes retained lines from oldest to newest.
func (r *LogRing[T]) At(i int) T { return r.entries[(r.first+i)%LogLimit] }

// Last copies just the requested suffix, in chronological order.
func (r *LogRing[T]) Last(n int) []T {
	n = min(n, len(r.entries))
	if n <= 0 {
		return nil
	}
	start := (r.first + len(r.entries) - n) % LogLimit
	out := make([]T, n)
	copied := copy(out, r.entries[start:])
	copy(out[copied:], r.entries)
	return out
}
