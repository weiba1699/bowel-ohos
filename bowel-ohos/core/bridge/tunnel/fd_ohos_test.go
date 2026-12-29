//go:build ohos_fd_test

package tunnel

import (
	"context"
	"errors"
	"net"
	"os"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	tun "github.com/metacubex/sing-tun"
	"github.com/metacubex/sing/common/logger"
)

// Use the OHOS private modfile. net.Pipe exercises real deadline wakeups
// without a VPN interface, a controller or any external traffic.
type simulatedTun struct {
	net.Conn
	read func([]byte) (int, error)
}

func (d *simulatedTun) Read(p []byte) (int, error) { return d.read(p) }

func startFDStack(t *testing.T, d tun.Tun) tun.Stack {
	t.Helper()
	s, err := tun.NewMipstack(tun.StackOptions{Context: t.Context(), Tun: d, TunOptions: tun.Options{MTU: 1500}, Logger: logger.NOP()})
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Start(); err != nil {
		t.Fatal(err)
	}
	return s
}

func TestTunFDCancelAndJoinBeforeDeviceClose(t *testing.T) {
	device, peer := net.Pipe()
	defer device.Close()
	defer peer.Close()
	entered, woke, release := make(chan struct{}), make(chan error, 1), make(chan struct{})
	var reads atomic.Int32
	s := startFDStack(t, &simulatedTun{device, func(p []byte) (int, error) {
		if reads.Add(1) != 1 {
			return 0, os.ErrClosed
		}
		close(entered)
		n, err := device.Read(p)
		woke <- err
		<-release // force Close to join the old loop, even after its read woke
		return n, err
	}})
	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		t.Fatal("reader never entered Read")
	}
	closed := make(chan error, 1)
	go func() { closed <- s.Close() }()
	select {
	case err := <-closed:
		close(release)
		t.Fatalf("stack returned before interrupting the blocked reader: %v", err)
	case err := <-woke:
		if !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("Read wakeup = %v", err)
		}
	case <-time.After(2 * time.Second):
		close(release)
		t.Fatal("reader still asleep")
	}
	select {
	case <-closed:
		close(release)
		t.Fatal("stack did not wait for the read loop to return")
	case <-time.After(10 * time.Millisecond):
	}
	close(release)
	select {
	case err := <-closed:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("shutdown stuck after releasing reader")
	}
	if reads.Load() != 1 || s.(interface{ ReadAlive() bool }).ReadAlive() {
		t.Fatalf("retired reader still active, reads = %d", reads.Load())
	}
	if err := device.SetDeadline(time.Time{}); err != nil {
		t.Fatalf("stack closed the listener's device: %v", err)
	}
}

func TestTunFDProbeRead(t *testing.T) {
	for _, stuck := range []bool{false, true} {
		device, peer := net.Pipe()
		entered, resume := make(chan struct{}), make(chan struct{})
		var reads atomic.Int32
		s := startFDStack(t, &simulatedTun{device, func(p []byte) (int, error) {
			if reads.Add(1) == 1 {
				close(entered)
				if stuck {
					<-resume
				}
			}
			return device.Read(p)
		}})
		<-entered
		probe := s.(interface{ ProbeRead(context.Context) bool }).ProbeRead
		ctx, cancel := context.WithTimeout(t.Context(), 150*time.Millisecond)
		ok := probe(ctx)
		cancel()
		close(resume)
		if ok == stuck {
			t.Errorf("reader stuck=%t, health=%t", stuck, ok)
		}
		// A late wake-up must clear its own deadline, not acknowledge the next probe.
		limit := time.Now().Add(time.Second)
		for reads.Load() < 2 && time.Now().Before(limit) {
			time.Sleep(time.Millisecond)
		}
		ctx, cancel = context.WithTimeout(t.Context(), time.Second)
		if !probe(ctx) {
			t.Error("idle reader did not respond after wake-up")
		}
		cancel()
		if err := s.Close(); err != nil || probe(t.Context()) {
			t.Errorf("probe after close or failed close: %v", err)
		}
		device.Close()
		peer.Close()
	}
}

func TestTunFDWrappedBadDescriptorIsTerminal(t *testing.T) {
	device, peer := net.Pipe()
	defer device.Close()
	defer peer.Close()
	var reads atomic.Int32
	s := startFDStack(t, &simulatedTun{device, func([]byte) (int, error) {
		switch reads.Add(1) {
		case 1:
			return 0, syscall.EINTR
		case 2:
			return 0, &os.PathError{Op: "read", Path: "tun", Err: syscall.EBADF}
		default:
			return 0, os.ErrClosed // bound a regression instead of flooding logs
		}
	}})
	defer s.Close()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if reads.Load() > 2 {
			t.Fatal("read retried after EBADF")
		}
		if live, ok := s.(interface{ ReadAlive() bool }); ok && !live.ReadAlive() && reads.Load() == 2 {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("unexpected read lifecycle, reads = %d", reads.Load())
}
