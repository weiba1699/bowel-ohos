//go:build linux && cgo

package main

/*
#include <stdlib.h>

typedef void (*emit_fn)(const char*, const char*);

static void bowel_emit(void* fn, char* n, char* p) {
	((emit_fn)fn)(n, p);
}
*/
import "C"

import (
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"github.com/metacubex/mihomo/constant"
	"github.com/oboo/moho/mobile/bridge"
	"github.com/oboo/moho/mobile/bridge/tunnel"
	"github.com/sirupsen/logrus"
)

var (
	stateMu sync.Mutex
	appDir  string
	emitFn  unsafe.Pointer
	// bridgeCallMu serializes UI calls. The interface now invokes the
	// bridge from N-API worker threads (async work), so two requests can
	// run at once; the Go bridge keeps some state without a lock, and a
	// concurrent map write is a fatal error recover can't catch.
	bridgeCallMu sync.Mutex
)

// emitSink forwards what the bridge pushes to the ArkTS thread-safe function.
type emitSink struct{}

func (emitSink) Emit(name, payload string) {
	stateMu.Lock()
	fn := emitFn
	stateMu.Unlock()
	if fn == nil {
		return
	}
	n := C.CString(name)
	p := C.CString(payload)
	C.bowel_emit(fn, n, p)
	C.free(unsafe.Pointer(n))
	C.free(unsafe.Pointer(p))
}

func errorCString(err error) *C.char {
	return C.CString(err.Error())
}

//export BowelStart
func BowelStart(dir *C.char, fn unsafe.Pointer) (out *C.char) {
	// bridge.Start opens provider files and rule sets; a panic there must
	// reach the interface as an error, not abort the Flutter process.
	defer func() {
		if r := recover(); r != nil {
			log.Printf("[core] panic starting bridge: %v\n%s", r, debug.Stack())
			out = errorCString(fmt.Errorf("panic starting bridge: %v", r))
		}
	}()
	d := C.GoString(dir)
	if d == "" {
		return C.CString("empty dir")
	}
	stateMu.Lock()
	appDir = d
	emitFn = fn
	stateMu.Unlock()
	if err := os.MkdirAll(d, 0o700); err != nil {
		return errorCString(err)
	}
	attachLogFile(d)
	logGeoData(d)
	if err := bridge.Start(d, emitSink{}); err != nil {
		return errorCString(err)
	}
	return nil
}

// BowelSetAppDir tells the core where its files live **without** starting the
// bridge.
//
// The VPN extension needs exactly this: it runs the tunnel itself (mihomo
// lives in the extension), and `startTunnel` only reads the package-level
// appDir to find config.yaml. Starting a second bridge there would open the
// same provider store, rule sets, webdav loop and stats.json as the app's
// bridge — the two would overwrite each other's node lists and traffic
// counters, which shows up as "traffic is all messed up" in the interface.
//
//export BowelSetAppDir
func BowelSetAppDir(dir *C.char) C.int {
	d := C.GoString(dir)
	if d == "" {
		return -1
	}
	stateMu.Lock()
	appDir = d
	stateMu.Unlock()
	return 0
}

// logGeoData says whether the routing data the bundled rules need is
// there. A missing or truncated file is the difference between "国内网站"
// matching and every name falling through to the default route, and the
// reason is invisible from the interface.
func logGeoData(dir string) {
	for _, name := range []string{"GeoSite.dat", "GeoIP.dat"} {
		st, err := os.Stat(filepath.Join(dir, name))
		if err != nil {
			log.Printf("[core] %s missing: %v (rules naming it will not match)", name, err)
			continue
		}
		log.Printf("[core] %s present: %d bytes", name, st.Size())
	}
}

// logFileMax is how long bowel.log grows before it is started over, its
// previous content kept as bowel.log.1. The core logs a line per
// connection: without a bound, a phone that runs it for weeks writes
// hundreds of megabytes and every log line gets slower on the way.
const logFileMax = 4 << 20

// logFile is there so the file outlives attachLogFile: closing it is not
// the garbage collector's to decide.
var logFile *rotatingFile

// attachLogFile mirrors Go and mihomo logs into filesDir/bowel.log.
// Without it a c-shared library's stdout/stderr goes nowhere on OHOS and
// a failed tunnel start leaves no evidence after the UI toast is gone.
func attachLogFile(dir string) {
	f, err := openRotating(filepath.Join(dir, "bowel.log"), logFileMax)
	if err != nil {
		return
	}
	logFile = f
	w := io.MultiWriter(os.Stderr, f)
	log.SetOutput(w)
	logrus.SetOutput(w)
}

//export BowelCall
func BowelCall(method, payload *C.char) (out *C.char) {
	// A panic in one request must not take the Flutter process down with
	// it; the interface shows the error and stays usable.
	defer func() {
		if r := recover(); r != nil {
			log.Printf("[core] panic in %s: %v\n%s", C.GoString(method), r, debug.Stack())
			data, _ := json.Marshal(map[string]string{"__error": fmt.Sprintf("panic: %v", r)})
			out = C.CString(string(data))
		}
	}()
	name, body := C.GoString(method), C.GoString(payload)
	if name == "planeHealth" || name == "planeNetwork" || name == "planeFinal" {
		return C.CString(tunnel.PlaneCall(name, body))
	}
	bridgeCallMu.Lock()
	defer bridgeCallMu.Unlock()
	result, err := bridge.Call(name, body)
	if err != nil {
		data, _ := json.Marshal(map[string]string{"__error": err.Error()})
		return C.CString(string(data))
	}
	return C.CString(result)
}

//export BowelSetVPNStatus
func BowelSetVPNStatus(status, errText *C.char) {
	bridge.SetVPNStatus(C.GoString(status), C.GoString(errText))
}

//export BowelSetAppRules
func BowelSetAppRules(on C.int) {
	bridge.SetAppRules(on != 0)
}

var (
	tunBridgeListeners []*tunBridgeListener
	tunBridgeLock      sync.Mutex
	tunStartedAt       atomic.Int64
	tunLife            = tunLifecycle{
		startFn: startTunnel,
		stopFn: func() error {
			tunnel.Stop()
			return nil
		},
		closeFn: syscall.Close,
		readyFn: func(int) {
			tunStartedAt.Store(time.Now().UnixMilli())
		},
	}
)

type tunBridgeListener struct {
	net.Listener
	conn net.Conn // protected by tunBridgeLock
	done chan struct{}
}

//export BowelListenTun
func BowelListenTun(sockPathChar *C.char) C.int {
	sockPath := C.GoString(sockPathChar)
	tunBridgeLock.Lock()
	defer tunBridgeLock.Unlock()

	isAbstract := strings.HasPrefix(sockPath, "@")
	if !isAbstract {
		_ = os.Remove(sockPath)
	}
	l, err := net.Listen("unix", sockPath)
	if err != nil {
		log.Printf("[TUN Bridge] Listen error: %v", err)
		return -1
	}
	listenerState := &tunBridgeListener{Listener: l, done: make(chan struct{})}
	tunBridgeListeners = append(tunBridgeListeners, listenerState)
	epoch := tunLife.generation()
	log.Printf("[TUN Bridge] listening on %s (abstract=%v)", sockPath, isAbstract)

	go func(listener net.Listener, path string) {
		defer close(listenerState.done)
		defer listener.Close()
		if !strings.HasPrefix(path, "@") {
			defer os.Remove(path)
		}
		defer func() {
			tunBridgeLock.Lock()
			for i, item := range tunBridgeListeners {
				if item == listenerState {
					tunBridgeListeners = append(tunBridgeListeners[:i], tunBridgeListeners[i+1:]...)
					break
				}
			}
			tunBridgeLock.Unlock()
		}()

		startedAt := time.Now()
		if ul, ok := listener.(*net.UnixListener); ok {
			_ = ul.SetDeadline(time.Now().Add(120 * time.Second))
		}
		conn, err := listener.Accept()
		if err != nil {
			if tunStartedSince(startedAt) {
				log.Printf("[TUN Bridge] listener %s expired after tunnel already started", path)
			} else {
				log.Printf("[TUN Bridge] Accept error: %v", err)
			}
			return
		}
		defer conn.Close()
		tunBridgeLock.Lock()
		listenerState.conn = conn
		tunBridgeLock.Unlock()
		if tunLife.generation() != epoch {
			return
		}

		uconn, ok := conn.(*net.UnixConn)
		if !ok {
			log.Printf("[TUN Bridge] not unix conn")
			return
		}

		_ = uconn.SetReadDeadline(time.Now().Add(30 * time.Second))
		buf := make([]byte, 1)
		oob := make([]byte, syscall.CmsgSpace(4))
		_, oobn, _, _, err := uconn.ReadMsgUnix(buf, oob)
		if err != nil {
			log.Printf("[TUN Bridge] ReadMsgUnix error: %v", err)
			return
		}
		msgs, err := syscall.ParseSocketControlMessage(oob[:oobn])
		if err != nil {
			log.Printf("[TUN Bridge] ParseSocketControlMessage error: %v", err)
			return
		}
		for _, msg := range msgs {
			fds, err := syscall.ParseUnixRights(&msg)
			if err == nil && len(fds) > 0 {
				log.Printf("[TUN Bridge] Received valid tun fd via SCM_RIGHTS: %d", fds[0])
				if !tunLife.startAt(fds[0], epoch) {
					_ = syscall.Close(fds[0])
				}
				for _, extra := range fds[1:] {
					_ = syscall.Close(extra)
				}
				return
			}
		}
		log.Printf("[TUN Bridge] No fd found in SCM_RIGHTS control message")
	}(l, sockPath)

	return 0
}

func tunStartedSince(since time.Time) bool {
	at := tunStartedAt.Load()
	return at > 0 && at >= since.UnixMilli()
}

func startTunnel(fd int) error {
	if fd <= 2 {
		return fmt.Errorf("invalid tun fd: %d", fd)
	}
	stateMu.Lock()
	dir := appDir
	stateMu.Unlock()
	if dir == "" {
		_ = syscall.Close(fd)
		return fmt.Errorf("tunnel started before BowelStart")
	}
	// The soft limit matches the desktop; mihomo owns the duplicated fd
	// once Start enters configuration, including partial startup failures.
	return tunnel.Start(dir, int32(fd), 256)
}

//export BowelStartTunnel
func BowelStartTunnel(fd C.int) C.int {
	if fd <= 2 {
		log.Printf("[TUN] refused invalid tun fd: %d", fd)
		return -1
	}
	// 调用方传进来的是 dup 过的副本，平台仍持有原 fd；失败的 fd 不做二次
	// close，避免 mihomo 已接管后又关到被复用的描述符。
	tunLife.start(int(fd))
	return 0
}

//export BowelStopTunnel
func BowelStopTunnel() {
	tunBridgeLock.Lock()
	listeners := tunBridgeListeners
	tunBridgeListeners = nil
	tunLife.stop(func() error {
		for _, listener := range listeners {
			_ = listener.Close()
			tunBridgeLock.Lock()
			conn := listener.conn
			tunBridgeLock.Unlock()
			if conn != nil {
				_ = conn.Close()
			}
			<-listener.done
		}
		return nil
	})
	tunBridgeLock.Unlock()
}

//export BowelTunnelStopping
func BowelTunnelStopping() C.int {
	if tunLife.stopping() {
		return 1
	}
	return 0
}

//export BowelTunnelRunning
func BowelTunnelRunning() C.int {
	if tunLife.alive.Load() {
		return 1
	}
	return 0
}

//export BowelTunnelStats
func BowelTunnelStats() *C.char {
	if !tunLife.alive.Load() {
		return C.CString("")
	}
	return C.CString(tunnel.GoStats())
}

//export BowelVersion
func BowelVersion() *C.char {
	return C.CString(fmt.Sprintf("bowel-ohos (mihomo %s)", constant.Version))
}

//export BowelFree
func BowelFree(s *C.char) {
	if s != nil {
		C.free(unsafe.Pointer(s))
	}
}

func main() {}
