package main

import (
	"encoding/json"
	"fmt"
	"os"

	"github.com/oboo/moho/internal/backup"
	"github.com/oboo/moho/internal/routes"
	"github.com/oboo/moho/internal/settings"
)

func main() {
	in, out := os.Args[1], os.Args[2]
	data, err := os.ReadFile(in)
	if err != nil {
		fmt.Println("read:", err)
		os.Exit(1)
	}
	b, err := backup.Decode(data, "")
	if err != nil {
		fmt.Println("decode:", err)
		os.Exit(1)
	}
	s, err := settings.Decode(b.Settings)
	if err != nil {
		fmt.Println("settings:", err)
		os.Exit(1)
	}
	s.Rules = []routes.UserRule{
		{Kind: "geo", Value: "private", Route: "direct"},
		{Kind: "geoip", Value: "private", Route: "direct"},
		{Kind: "geo", Value: "cn", Route: "direct"},
		{Kind: "geoip", Value: "CN", Route: "direct"},
		{Kind: "geo", Value: "telegram", Route: "telegram"},
		{Kind: "geo", Value: "openai", Route: "ai"},
		{Kind: "geo", Value: "anthropic", Route: "ai"},
		{Kind: "geo", Value: "netflix", Route: "media"},
		{Kind: "geo", Value: "youtube", Route: "media"},
		{Kind: "geo", Value: "disney", Route: "media"},
		{Kind: "geo", Value: "hbo", Route: "media"},
		{Kind: "geo", Value: "primevideo", Route: "media"},
	}
	for i := range s.Routing.Groups {
		if s.Routing.Groups[i].ID == "default" {
			p := s.Routing.Groups[i].Policy
			p.Mode = "auto"
			p.Fixed = ""
			s.Routing.Groups[i].Policy = p
			fmt.Println("default group: auto (was fixed)")
		}
	}
	if err := s.Validate(); err != nil {
		fmt.Println("validate:", err)
		os.Exit(1)
	}
	js, err := json.MarshalIndent(settings.Portable(s), "", "  ")
	if err != nil {
		fmt.Println("marshal:", err)
		os.Exit(1)
	}
	nb := backup.Bundle{
		Manifest:      b.Manifest,
		Settings:      js,
		Providers:     b.Providers,
		ProviderFiles: b.ProviderFiles,
		RuleSets:      b.RuleSets,
		RuleSetFiles:  b.RuleSetFiles,
	}
	nb.Manifest.Format = backup.Format
	enc, err := backup.Encode(nb, "")
	if err != nil {
		fmt.Println("encode:", err)
		os.Exit(1)
	}
	if err := os.WriteFile(out, enc, 0o644); err != nil {
		fmt.Println("write:", err)
		os.Exit(1)
	}
	// read back
	back, err := backup.Decode(enc, "")
	if err != nil {
		fmt.Println("reread:", err)
		os.Exit(1)
	}
	rs, err := settings.Decode(back.Settings)
	if err != nil {
		fmt.Println("reread settings:", err)
		os.Exit(1)
	}
	if err := rs.Validate(); err != nil {
		fmt.Println("reread validate:", err)
		os.Exit(1)
	}
	fmt.Printf("ok: %d bytes, rules=%d, providers=%d files=%d, rulesetFiles=%d\n", len(enc), len(rs.Rules), len(back.Providers), len(back.ProviderFiles), len(back.RuleSetFiles))
	for _, r := range rs.Rules {
		fmt.Printf("  rule %s,%s -> %s\n", r.Kind, r.Value, r.Route)
	}
}
