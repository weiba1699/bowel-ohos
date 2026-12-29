package main

import (
	"fmt"
	"log"
	"runtime/debug"
	"sync"
	"sync/atomic"
)

// tunLifecycle orders the blocking core operations without blocking the caller.
// Its mutex only protects submission and the final ready publication.
type tunLifecycle struct {
	mu          sync.Mutex
	epoch       uint64
	queue       []tunCommand
	working     bool
	stopPending int
	failed      bool
	alive       atomic.Bool
	startFn     func(int) error
	stopFn      func() error
	closeFn     func(int) error
	readyFn     func(int) // state publication only; called with mu held
}

type tunCommand struct {
	fd      int
	epoch   uint64
	cleanup func() error // non-nil marks a stop command
}

func (t *tunLifecycle) generation() uint64 {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.epoch
}

func (t *tunLifecycle) start(fd int) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.enqueue(tunCommand{fd: fd, epoch: t.epoch})
}

// startAt binds an SCM_RIGHTS receiver to the session that opened its listener.
// A rejected fd remains the receiver's responsibility and never reaches mihomo.
func (t *tunLifecycle) startAt(fd int, epoch uint64) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if epoch != t.epoch {
		return false
	}
	t.enqueue(tunCommand{fd: fd, epoch: epoch})
	return true
}

func (t *tunLifecycle) stop(cleanup func() error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.epoch++
	t.alive.Store(false)
	// Repeated stops with no intervening command share the existing shutdown.
	if len(t.queue) > 0 && t.queue[len(t.queue)-1].cleanup != nil && cleanup == nil {
		return
	}
	if cleanup == nil {
		cleanup = func() error { return nil }
	}
	t.stopPending++
	t.enqueue(tunCommand{cleanup: cleanup})
}

func (t *tunLifecycle) stopping() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.stopPending > 0 || t.failed
}

// enqueue is called with mu held. Only this worker calls Start, Stop or Close.
func (t *tunLifecycle) enqueue(cmd tunCommand) {
	t.queue = append(t.queue, cmd)
	if !t.working {
		t.working = true
		go t.run()
	}
}

func (t *tunLifecycle) run() {
	for {
		t.mu.Lock()
		if len(t.queue) == 0 {
			t.working = false
			t.mu.Unlock()
			return
		}
		cmd := t.queue[0]
		t.queue[0] = tunCommand{}
		t.queue = t.queue[1:]
		if cmd.cleanup != nil {
			t.mu.Unlock()
			// Always try both pieces of cleanup, even if one panics.
			stopErr := tunOperation("stop", t.stopFn)
			cleanupErr := tunOperation("listener cleanup", cmd.cleanup)
			t.mu.Lock()
			t.failed = t.failed || stopErr != nil || cleanupErr != nil
			t.stopPending--
			t.mu.Unlock()
			continue
		}
		canceled := cmd.epoch != t.epoch || t.failed || t.alive.Load()
		t.mu.Unlock()
		if canceled {
			// Ownership has not passed to Start: dispose this duplicate once.
			if err := tunOperation("close canceled fd", func() error { return t.closeFn(cmd.fd) }); err != nil {
				t.mu.Lock()
				t.failed = true
				t.mu.Unlock()
			}
			continue
		}
		err := tunOperation("start", func() error { return t.startFn(cmd.fd) })
		t.mu.Lock()
		ready := err == nil && cmd.epoch == t.epoch && !t.failed
		if ready {
			t.alive.Store(true)
			if t.readyFn != nil {
				t.readyFn(cmd.fd)
			}
		}
		t.mu.Unlock()
		// Logging may wait for storage; submission must remain available.
		if ready {
			log.Printf("[TUN] tunnel started with fd=%d", cmd.fd)
		}
		// Once Start was entered, mihomo may own fd even on error/panic.
	}
}

func tunOperation(name string, fn func() error) (err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("%s panic: %v", name, r)
			log.Printf("[TUN] %v\n%s", err, debug.Stack())
		} else if err != nil {
			log.Printf("[TUN] %s failed: %v", name, err)
		}
	}()
	return fn()
}
