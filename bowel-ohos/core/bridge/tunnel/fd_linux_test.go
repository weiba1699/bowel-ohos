//go:build linux && ohos_fd_test

package tunnel

import (
	"testing"
	"time"

	tun "github.com/metacubex/sing-tun"
	"golang.org/x/sys/unix"
)

// A blocking socketpair and its dup take the same NativeTun path as the VPN
// extension. No /dev/net/tun, routes, network access or privileges required.
func TestTunFDLinuxDupAndReuse(t *testing.T) {
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(pair[0])
	defer unix.Close(pair[1])
	fd, err := unix.Dup(pair[0])
	if err != nil {
		t.Fatal(err)
	}
	d, err := tun.New(tun.Options{FileDescriptor: fd, MTU: 1500, DNSMode: tun.DNSModeDisabled})
	if err != nil {
		t.Fatal(err)
	}
	s := startFDStack(t, d)
	done := make(chan error, 1)
	go func() { done <- s.Close() }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("idle NativeTun did not exit")
	}
	if _, err := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0); err != nil {
		t.Fatalf("stack closed dup before listener: %v", err)
	}
	if err := d.Close(); err != nil {
		t.Fatal(err)
	}
	next, err := unix.Dup(pair[0]) // never use dup2 to overwrite an unrelated fd
	if err != nil {
		t.Fatalf("platform original was closed: %v", err)
	}
	defer unix.Close(next)
	if next != fd {
		t.Fatalf("expected reuse of %d, got %d", fd, next)
	}
	_ = s.Close()
	_ = d.Close()
	if _, err := unix.Write(pair[1], []byte{7}); err != nil {
		t.Fatal(err)
	}
	var b [1]byte
	if n, _, err := unix.Recvfrom(next, b[:], unix.MSG_DONTWAIT); err != nil || n != 1 || b[0] != 7 {
		t.Fatalf("replacement fd lost its packet: n=%d byte=%d err=%v", n, b[0], err)
	}
}
