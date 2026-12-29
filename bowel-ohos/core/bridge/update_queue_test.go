package bridge

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("timed out waiting for " + what)
}

// A tap during an update batch is queued, not dropped behind it.
func TestUpdateRequestQueuesBehindRunningBatch(t *testing.T) {
	x := testBridge(t)
	x.store.Vet = x.vetUpdate
	var hitsMu sync.Mutex
	hits := map[string]int{}
	var block atomic.Bool
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hitsMu.Lock()
		hits[r.URL.Path]++
		hitsMu.Unlock()
		if block.Load() && r.URL.Path == "/a" {
			<-release
		}
		_, _ = io.WriteString(w, nodesYAML)
	}))
	defer srv.Close()
	for _, path := range []string{"/a", "/b"} {
		if err := x.addProvider(context.Background(), srv.URL+path); err != nil {
			t.Fatal(err)
		}
	}
	ids := map[string]string{}
	for _, p := range x.store.List() {
		for _, path := range []string{"/a", "/b"} {
			if p.Source == srv.URL+path {
				ids[p.Source] = p.ID
			}
		}
	}
	if len(ids) != 2 {
		t.Fatalf("added providers = %v", ids)
	}
	hit := func(path string) int {
		hitsMu.Lock()
		defer hitsMu.Unlock()
		return hits[path]
	}
	block.Store(true)
	x.updateProviderInBackground(ids[srv.URL+"/a"])
	waitFor(t, "the first update to reach /a", func() bool { return hit("/a") == 2 })
	x.updateProviderInBackground(ids[srv.URL+"/a"])
	x.updateProviderInBackground(ids[srv.URL+"/b"])
	close(release)
	waitFor(t, "the queued update to finish", func() bool {
		x.mu.Lock()
		defer x.mu.Unlock()
		return !x.updating && x.pendingIDs == nil && !x.pendingAll
	})
	if got := hit("/a"); got != 3 {
		t.Errorf("/a fetched %d times, want 3 (add, first update, queued update)", got)
	}
	if got := hit("/b"); got != 2 {
		t.Errorf("/b fetched %d times, want 2 (add, queued update)", got)
	}
}

// Update-all asked for during a batch waits for the batch and then refreshes
// every enabled subscription, including ones not in the running batch.
func TestUpdateAllQueuesBehindRunningBatch(t *testing.T) {
	x := testBridge(t)
	x.store.Vet = x.vetUpdate
	var hitsMu sync.Mutex
	hits := map[string]int{}
	var block atomic.Bool
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hitsMu.Lock()
		hits[r.URL.Path]++
		hitsMu.Unlock()
		if block.Load() && r.URL.Path == "/a" {
			<-release
		}
		_, _ = io.WriteString(w, nodesYAML)
	}))
	defer srv.Close()
	for _, path := range []string{"/a", "/b"} {
		if err := x.addProvider(context.Background(), srv.URL+path); err != nil {
			t.Fatal(err)
		}
	}
	var idA string
	for _, p := range x.store.List() {
		if p.Source == srv.URL+"/a" {
			idA = p.ID
		}
	}
	if idA == "" {
		t.Fatal("no provider for /a")
	}
	hit := func(path string) int {
		hitsMu.Lock()
		defer hitsMu.Unlock()
		return hits[path]
	}
	block.Store(true)
	x.updateProviderInBackground(idA)
	waitFor(t, "the first update to reach /a", func() bool { return hit("/a") == 2 })
	x.updateAllInBackground()
	close(release)
	waitFor(t, "the queued update-all to finish", func() bool {
		x.mu.Lock()
		defer x.mu.Unlock()
		return !x.updating && x.pendingIDs == nil && !x.pendingAll
	})
	if got := hit("/a"); got != 3 {
		t.Errorf("/a fetched %d times, want 3 (add, first update, update-all)", got)
	}
	if got := hit("/b"); got != 2 {
		t.Errorf("/b fetched %d times, want 2 (add, update-all)", got)
	}
}
