package bridge

import (
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/oboo/moho/internal/core"
	"github.com/oboo/moho/internal/routes"
	"gopkg.in/yaml.v3"
)

func TestInlineLocalProviders(t *testing.T) {
	link := "ss://YWVzLTEyOC1nY206eA==@192.0.2.1:8388#node"
	for _, tc := range []struct {
		name string
		body string
	}{
		{"yaml", "proxies:\n  - {name: node, type: ss, server: 192.0.2.1, port: 8388, cipher: aes-128-gcm, password: x}\n"},
		{"link", link},
		{"base64", base64.StdEncoding.EncodeToString([]byte(link))},
	} {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "provider.txt")
			if err := os.WriteFile(path, []byte(tc.body), 0o600); err != nil {
				t.Fatal(err)
			}
			refs := []core.ProviderRef{{ID: "test", Path: path, Only: []string{"node"}, Hidden: []string{"hidden"}, Via: "entry"}}
			if err := inlineLocalProviders(refs); err != nil {
				t.Fatal(err)
			}
			if len(refs[0].Payload) != 1 || refs[0].Payload[0]["name"] != "node" {
				t.Fatalf("payload = %+v", refs[0].Payload)
			}
			raw, err := core.BuildConfig(core.Input{
				Providers: refs, Routes: routes.Template(), Mode: "rule", MixedPort: 7899,
				ProbePort: 7900, TestURL: "https://example.test/", LogLevel: "info",
			})
			if err != nil {
				t.Fatal(err)
			}
			var cfg map[string]any
			if err := yaml.Unmarshal(raw, &cfg); err != nil {
				t.Fatal(err)
			}
			pv := cfg["proxy-providers"].(map[string]any)["p-test"].(map[string]any)
			if pv["type"] != "inline" || pv["path"] != nil || len(pv["payload"].([]any)) != 1 {
				t.Fatalf("provider still requires a file watcher: %+v", pv)
			}
			override := pv["override"].(map[string]any)
			if override["dialer-proxy"] != "entry" || override["additional-suffix"] != core.NodeSep+"test" ||
				pv["filter"] == nil || pv["exclude-filter"] == nil || pv["health-check"] == nil {
				t.Fatalf("inline provider lost its filters or health check: %+v", pv)
			}

			// Each configuration reload takes a fresh snapshot of the managed file.
			next := "proxies:\n  - {name: updated, type: ss, server: 192.0.2.2, port: 8388, cipher: aes-128-gcm, password: x}\n"
			if err := os.WriteFile(path, []byte(next), 0o600); err != nil {
				t.Fatal(err)
			}
			updated := []core.ProviderRef{{ID: "test", Path: path}}
			if err := inlineLocalProviders(updated); err != nil || updated[0].Payload[0]["name"] != "updated" {
				t.Fatalf("updated payload = %+v, %v", updated, err)
			}
		})
	}
}

func TestOHOSLocalProvidersReachConfig(t *testing.T) {
	if !ohosBuild {
		t.Skip("OHOS-only configuration path")
	}
	x := testBridge(t)
	id := x.store.List()[0].ID
	pv := config(t, x)["proxy-providers"].(map[string]any)["p-"+id].(map[string]any)
	if pv["type"] != "inline" || pv["path"] != nil || len(pv["payload"].([]any)) != 2 {
		t.Fatalf("OHOS provider still depends on file watching: %+v", pv)
	}
	const replacement = "proxies:\n  - {name: updated, type: ss, server: 192.0.2.3, port: 8388, cipher: aes-128-gcm, password: x}\n"
	if err := os.WriteFile(x.store.Path(id), []byte(replacement), 0o600); err != nil {
		t.Fatal(err)
	}
	pv = config(t, x)["proxy-providers"].(map[string]any)["p-"+id].(map[string]any)
	payload := pv["payload"].([]any)
	if len(payload) != 1 || payload[0].(map[string]any)["name"] != "updated" {
		t.Fatalf("configuration did not pick up the updated provider: %+v", pv)
	}
}

func TestInlineLocalProvidersKeepsPayloadAndErrors(t *testing.T) {
	payload := []map[string]any{{"name": "already inline", "type": "direct"}}
	refs := []core.ProviderRef{{ID: "inline", Path: "not-a-file", Payload: payload}}
	if err := inlineLocalProviders(refs); err != nil || fmt.Sprint(refs[0].Payload) != fmt.Sprint(payload) {
		t.Fatalf("existing payload changed: %+v, %v", refs, err)
	}
	if err := inlineLocalProviders([]core.ProviderRef{{ID: "missing", Path: "not-a-file"}}); err == nil {
		t.Fatal("missing provider file was accepted")
	}
	for _, body := range []string{"<html>not nodes</html>", "proxy-groups: []\n"} {
		path := filepath.Join(t.TempDir(), "bad.txt")
		if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
		bad := []core.ProviderRef{{ID: "bad", Path: path}}
		if err := inlineLocalProviders(bad); err == nil || bad[0].Payload != nil {
			t.Fatalf("invalid input turned into an empty successful provider: %+v, %v", bad, err)
		}
	}
}
