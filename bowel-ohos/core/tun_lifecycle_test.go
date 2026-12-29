package main

import (
	"errors"
	"log"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func waitTun(t *testing.T, ready func() bool) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for !ready() {
		if time.Now().After(deadline) {
			t.Fatal("tunnel lifecycle did not settle")
		}
		time.Sleep(time.Millisecond)
	}
}

func idleTun(life *tunLifecycle) bool {
	life.mu.Lock()
	defer life.mu.Unlock()
	return !life.working
}

func TestTunStopCancelsQueuedStartAndClosesOnlyItsDuplicate(t *testing.T) {
	entered, release := make(chan struct{}), make(chan struct{})
	var mu sync.Mutex
	var starts, closes []int
	stops := 0
	life := tunLifecycle{
		startFn: func(fd int) error { mu.Lock(); starts = append(starts, fd); mu.Unlock(); return nil },
		stopFn: func() error {
			stops++
			if stops == 1 {
				close(entered)
				<-release
			}
			return nil
		},
		closeFn: func(fd int) error { mu.Lock(); closes = append(closes, fd); mu.Unlock(); return nil },
	}
	life.stop(nil)
	<-entered
	life.start(77)
	life.stop(nil)
	close(release)
	waitTun(t, func() bool { return idleTun(&life) })
	mu.Lock()
	defer mu.Unlock()
	if len(starts) != 0 || len(closes) != 1 || closes[0] != 77 || life.alive.Load() || life.stopping() {
		t.Fatalf("canceled startup: starts=%v closes=%v alive=%v stopping=%v", starts, closes, life.alive.Load(), life.stopping())
	}
}

func TestTunStopDuringStartCannotPublishLateReady(t *testing.T) {
	entered, release := make(chan struct{}), make(chan struct{})
	stopped := make(chan struct{})
	ready := make(chan int, 1)
	life := tunLifecycle{
		startFn: func(int) error { close(entered); <-release; return nil },
		stopFn:  func() error { close(stopped); return nil },
		closeFn: func(int) error { t.Error("started fd ownership cannot be guessed"); return nil },
		readyFn: func(fd int) { ready <- fd },
	}
	life.start(77)
	<-entered
	life.stop(nil)
	if !life.stopping() || life.alive.Load() {
		t.Fatal("stop must invalidate readiness immediately")
	}
	close(release)
	<-stopped
	waitTun(t, func() bool { return idleTun(&life) })
	select {
	case <-ready:
		t.Fatal("old startup published readiness after stop")
	default:
	}
	if life.alive.Load() || life.stopping() {
		t.Fatal("stopped tunnel remained active")
	}
}

func TestTunStopReturnsWhileCleanupIsBlocked(t *testing.T) {
	entered, release := make(chan struct{}), make(chan struct{})
	life := tunLifecycle{
		startFn: func(int) error { return nil },
		stopFn:  func() error { close(entered); <-release; return nil },
		closeFn: func(int) error { return nil },
	}
	returned := make(chan struct{})
	go func() { life.stop(nil); close(returned) }()
	select {
	case <-returned:
	case <-time.After(time.Second):
		t.Fatal("stop blocked its caller")
	}
	<-entered
	if !life.stopping() {
		t.Fatal("cleanup was reported done before it returned")
	}
	close(release)
	waitTun(t, func() bool { return !life.stopping() })
}

func TestTunNewSessionRunsAfterCleanup(t *testing.T) {
	entered, release := make(chan struct{}), make(chan struct{})
	ready := make(chan int, 2)
	life := tunLifecycle{
		startFn: func(int) error { return nil },
		stopFn:  func() error { close(entered); <-release; return nil },
		closeFn: func(int) error { return nil },
		readyFn: func(fd int) { ready <- fd },
	}
	life.start(77)
	if <-ready != 77 {
		t.Fatal("initial startup failed")
	}
	old := life.generation()
	life.stop(nil)
	<-entered
	if life.startAt(88, old) {
		t.Fatal("old SCM receiver was allowed to revive a session")
	}
	life.start(99)
	select {
	case <-ready:
		t.Fatal("new session bypassed shutdown")
	default:
	}
	close(release)
	select {
	case fd := <-ready:
		if fd != 99 {
			t.Fatalf("ready fd=%d", fd)
		}
	case <-time.After(time.Second):
		t.Fatal("new session did not start")
	}
	waitTun(t, func() bool { return idleTun(&life) })
	if !life.alive.Load() || life.stopping() {
		t.Fatal("new session readiness missing")
	}
}

func TestTunShutdownPanicKeepsStoppingAndRejectsNewReadiness(t *testing.T) {
	life := tunLifecycle{
		startFn: func(int) error { t.Error("startup after failed cleanup"); return nil },
		stopFn:  func() error { panic("shutdown failed") },
		closeFn: func(int) error { return nil },
	}
	life.stop(nil)
	waitTun(t, func() bool { return idleTun(&life) })
	if !life.stopping() {
		t.Fatal("panic falsely reported successful cleanup")
	}
	life.start(77)
	waitTun(t, func() bool { return idleTun(&life) })
	if life.alive.Load() {
		t.Fatal("failed cleanup allowed readiness")
	}
}

type blockedTunLog struct {
	entered chan struct{}
	release chan struct{}
	once    sync.Once
}

func (w *blockedTunLog) Write(p []byte) (int, error) {
	if strings.Contains(string(p), "tunnel started with fd=") {
		w.once.Do(func() { close(w.entered) })
		<-w.release
	}
	return len(p), nil
}

func TestTunReadyLogDoesNotBlockSubmission(t *testing.T) {
	writer := &blockedTunLog{entered: make(chan struct{}), release: make(chan struct{})}
	previous := log.Writer()
	log.SetOutput(writer)
	var startedAt atomic.Int64
	life := tunLifecycle{
		startFn: func(int) error { return nil },
		stopFn:  func() error { return nil },
		closeFn: func(int) error { return nil },
		readyFn: func(int) { startedAt.Store(time.Now().UnixMilli()) },
	}
	defer func() {
		close(writer.release)
		waitTun(t, func() bool { return idleTun(&life) })
		log.SetOutput(previous)
	}()
	life.start(77)
	select {
	case <-writer.entered:
	case <-time.After(time.Second):
		t.Fatal("startup did not reach the log writer")
	}
	if startedAt.Load() == 0 || !life.alive.Load() {
		t.Fatal("readiness and timestamp must be published before logging")
	}
	var stopping atomic.Bool
	returned := make(chan struct{})
	go func() {
		life.stop(nil)
		stopping.Store(life.stopping())
		life.start(99)
		close(returned)
	}()
	select {
	case <-returned:
	case <-time.After(time.Second):
		t.Fatal("startup log blocked stop submission, status query or restart submission")
	}
	if !stopping.Load() || life.alive.Load() {
		t.Fatal("stop must invalidate readiness while the log writer is blocked")
	}
}

func TestTunFailedStartDoesNotCloseDescriptorWithUncertainOwnership(t *testing.T) {
	life := tunLifecycle{
		startFn: func(int) error { return errors.New("configuration failed after fd handoff") },
		stopFn:  func() error { return nil },
		closeFn: func(int) error { t.Error("fd may already be owned by mihomo"); return nil },
	}
	life.start(77)
	waitTun(t, func() bool { return idleTun(&life) })
	if life.alive.Load() {
		t.Fatal("failed startup reported ready")
	}
	life.stop(nil)
	waitTun(t, func() bool { return idleTun(&life) })
	if life.stopping() {
		t.Fatal("successful shutdown did not finish")
	}
}
