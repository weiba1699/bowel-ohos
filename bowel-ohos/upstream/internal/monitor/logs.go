package monitor

import (
	"net"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/oboo/moho/internal/mihomo"
)

const (
	streamInfoLimit    = 40
	streamWarningLimit = 20
	streamErrorLimit   = 20
	streamTextBytes    = 2048
)

// Only the controller stream is sampled. Separate one-second allowances
// keep an info flood from crowding out dial failures or core errors.
// The stream goroutine owns this state, including across reconnects.
type streamLogBudget struct {
	until                  time.Time
	info, warnings, errors int
}

func (b *streamLogBudget) take(l *mihomo.Log, now time.Time) bool {
	if !now.Before(b.until) {
		*b = streamLogBudget{until: now.Add(time.Second), info: streamInfoLimit, warnings: streamWarningLimit, errors: streamErrorLimit}
	}
	left := &b.info
	switch l.Type {
	case "error", "fatal", "panic":
		left = &b.errors
	case "warning", "warn":
		left = &b.warnings
	case "info", "debug":
	default:
		return false
	}
	if *left == 0 {
		return false
	}
	*left--
	if len(l.Payload) > streamTextBytes {
		end := streamTextBytes - len("…")
		for end > 0 && !utf8.RuneStart(l.Payload[end]) {
			end--
		}
		// Concatenation copies the prefix. The ring and any parsed failure
		// fields cannot pin the full controller message.
		l.Payload = l.Payload[:end] + "…"
	}
	return true
}

// dialFailure is what a log line of mihomo says about a connection that
// went nowhere: a failed dial, or a refusal.
type dialFailure struct {
	Network string // "tcp" / "udp"
	Group   string // the proxy (usually the rule's target group) mihomo dialed through
	Rule    string // rule type, e.g. "Domain"; empty in global/direct mode
	Payload string
	Source  string // ip:port of the client
	Process string // process name, if mihomo found it
	Host    string // destination host or IP
	Port    int
	Error   string
}

// mihomo's tunnel logs a failed dial, at level warning, as
//
//	[TCP] dial Refused (match Domain/refused.example) 127.0.0.1:62508(curl) --> refused.example:80 error: 127.0.0.1:1 connect error: dial tcp 127.0.0.1:1: connect: connection refused
//	[UDP] dial Refused (match IPCIDR/9.9.9.9/32) 127.0.0.1:51520(python3.11) --> 9.9.9.9:53 error: ...
//	[TCP] dial GLOBAL 127.0.0.1:62616(curl) --> global.example:80 error: ...   (no rule: global/direct mode)
//
// The source is "ip:port", "ip:port(process)", "ip:port(process, uid=N)"
// or "ip:port(uid=N)". Group names may contain spaces, process names
// parentheses and rule payloads slashes, hence the lazy groups anchored on
// the fixed " --> " and " error: ".
var dialFailRe = regexp.MustCompile(
	`^\[(TCP|UDP)\] dial (.+?) (?:\(match ([^/()]*)/(.*?)\) )?(\[[^\]]*\]:\d+|[^\s()]+)(?:\((.*?)\))? --> (\S+) error: (.*)$`)

// mihomo's tunnel logs what a rule refused, at level info, as
//
//	[TCP] 127.0.0.1:50567(curl) --> x.example:80 match DomainSuffix(example.com) using REJECT
//	[UDP] 127.0.0.1:53631 --> 192.0.2.7:53 match IPCIDR(192.0.2.0/24) using REJECT
//
// A group left with no node ends in REJECT too, but is logged by the
// group's name: only a rule aimed straight at REJECT matches here.
var rejectedRe = regexp.MustCompile(
	`^\[(TCP|UDP)\] (\[[^\]]*\]:\d+|[^\s()]+)(?:\((.*?)\))? --> (\S+) match ([^\s()]+)(?:\((.*)\))? using REJECT$`)

// Reject is the name of mihomo's refusing outbound.
const Reject = "REJECT"

func parseDialFailure(text string) (dialFailure, bool) {
	g := dialFailRe.FindStringSubmatch(strings.TrimSpace(text))
	if g == nil {
		return dialFailure{}, false
	}
	f := dialFailure{Network: strings.ToLower(g[1]), Group: g[2], Rule: g[3], Payload: g[4], Source: g[5], Error: g[8]}
	f.place(g[6], g[7])
	return f, true
}

// parseRejected reads a line saying a rule refused a connection; the
// result has no Error.
func parseRejected(text string) (dialFailure, bool) {
	g := rejectedRe.FindStringSubmatch(strings.TrimSpace(text))
	if g == nil {
		return dialFailure{}, false
	}
	f := dialFailure{Network: strings.ToLower(g[1]), Group: Reject, Rule: g[5], Payload: g[6], Source: g[2]}
	f.place(g[3], g[4])
	return f, true
}

// place fills in the process and the destination, as the log wrote them.
func (f *dialFailure) place(process, target string) {
	f.Process, f.Host = process, target
	if i := strings.Index(f.Process, ", uid="); i >= 0 {
		f.Process = f.Process[:i]
	} else if strings.HasPrefix(f.Process, "uid=") {
		f.Process = ""
	}
	if h, p, err := net.SplitHostPort(target); err == nil {
		f.Host = h
		f.Port, _ = strconv.Atoi(p)
	}
}

// ownerOf asks the system whose socket f came from, when the core didn't
// say. The client may still be waiting on it.
func (m *Monitor) ownerOf(f dialFailure) string {
	if f.Process != "" || m.FindProcess == nil {
		return ""
	}
	src, err := netip.ParseAddrPort(f.Source)
	if err != nil {
		return ""
	}
	return m.FindProcess(f.Network, src)
}

// Note adds a line of bowel's own among the core's, as info.
func (m *Monitor) Note(text string) {
	if m != nil {
		m.addLog(mihomo.Log{Type: "info", Payload: text}, time.Now())
	}
}

// addLog keeps one line and records failed or rejected connections. Both
// parsing and socket owner lookup run outside the snapshot lock.
func (m *Monitor) addLog(l mihomo.Log, now time.Time) {
	var f dialFailure
	var parsed bool
	switch l.Type {
	case "info":
		f, parsed = parseRejected(l.Payload)
	case "warning", "error":
		f, parsed = parseDialFailure(l.Payload)
		if m.SkipGroup != "" && f.Group == m.SkipGroup {
			parsed = false
		}
	}
	var owner string
	if parsed {
		owner = m.ownerOf(f)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.seq++
	m.logs.Add(Log{Seq: m.seq, Time: now, Level: l.Type, Text: l.Payload})
	if !parsed || m.repeated(f, now) {
		return
	}
	if l.Type == "info" {
		m.blocked = push(m.blocked, m.connOf(f, owner, "blocked", now), maxClosed)
		return
	}
	c := m.connOf(f, owner, "failed", now)
	m.closed = push(m.closed, c, maxClosed)
	m.events = push(m.events, Event{Time: now, App: c.App, Host: f.Host, Chains: c.Chains, Failed: true, Error: f.Error}, maxEvents)
}

// repeated says whether f was logged moments ago: mihomo retries a TCP dial
// several times within a few seconds, each logged alike, and a UDP client
// sends again. The client's source port tells one attempt from another.
func (m *Monitor) repeated(f dialFailure, now time.Time) bool {
	for k, t := range m.recentFail {
		if now.Sub(t) > time.Minute {
			delete(m.recentFail, k)
		}
	}
	key := f.Network + "|" + f.Source + "|" + f.Host + ":" + strconv.Itoa(f.Port) + "|" + f.Group
	_, dup := m.recentFail[key]
	m.recentFail[key] = now
	return dup
}

// connOf is the connection a log line stands for, one that ended at once.
func (m *Monitor) connOf(f dialFailure, owner, status string, now time.Time) Conn {
	m.failSeq++
	proc := m.paths[f.Process]
	if owner != "" {
		proc = owner
	}
	c := Conn{
		ID:      status + "-" + strconv.FormatInt(m.failSeq, 10),
		App:     appName(f.Process, proc),
		Process: proc,
		Host:    f.Host,
		Port:    f.Port,
		Network: f.Network,
		Rule:    f.Rule,
		Payload: f.Payload,
		Start:   now,
		End:     now,
		Status:  status,
		Error:   f.Error,
	}
	if net.ParseIP(f.Host) != nil {
		c.IP = f.Host
	}
	if f.Group != "" {
		c.Chains = []string{f.Group}
	}
	return c
}
