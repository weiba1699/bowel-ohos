package localapi

import (
	"os"
	"sync"
	"testing"
)

func TestConcurrentFirstStart(t *testing.T) {
	dir := t.TempDir()
	start := make(chan struct{})
	var wg sync.WaitGroup
	var keys [32]string
	for i := range keys {
		wg.Go(func() {
			<-start
			cfg := map[string]any{"external-controller-unix": "ignored", "secret": "ignored"}
			if err := Configure(dir, cfg); err != nil {
				t.Error(err)
				return
			}
			if len(cfg) != 2 || cfg["external-controller"] != Address {
				t.Error("unexpected controller settings")
			}
			keys[i], _ = cfg["secret"].(string)
		})
	}
	close(start)
	wg.Wait()
	key, err := Secret(dir)
	if err != nil || len(key) != 64 {
		t.Fatal("no published installation key")
	}
	for _, got := range keys {
		if got != key {
			t.Fatal("concurrent starts used different installation keys")
		}
	}
	if entries, err := os.ReadDir(dir); err != nil || len(entries) != 1 || entries[0].Name() != "controller.key" {
		t.Fatal("temporary controller files left behind")
	}
}
