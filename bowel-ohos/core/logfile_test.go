package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The log started over at max, and the one before it was kept.
func TestRotatingFileKeepsTheLogBounded(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "bowel.log")
	f, err := openRotating(path, 100)
	if err != nil {
		t.Fatal(err)
	}
	for range 5 {
		if _, err := f.Write([]byte(strings.Repeat("x", 40))); err != nil {
			t.Fatal(err)
		}
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	now, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if now.Size() >= 100 {
		t.Errorf("the log is %d bytes, want it under the bound", now.Size())
	}
	old, err := os.Stat(path + ".1")
	if err != nil {
		t.Fatalf("the log before it is gone: %v", err)
	}
	if old.Size() < 100 {
		t.Errorf("the log before it is %d bytes, want what reached the bound", old.Size())
	}
}

// A file that already reached max is started over as it is opened.
func TestRotatingFileRotatesWhenOpened(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "bowel.log")
	if err := os.WriteFile(path, []byte(strings.Repeat("x", 200)), 0o600); err != nil {
		t.Fatal(err)
	}
	f, err := openRotating(path, 100)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	now, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if now.Size() != 0 {
		t.Errorf("the log is %d bytes, want a new one", now.Size())
	}
	if old, err := os.Stat(path + ".1"); err != nil || old.Size() != 200 {
		t.Errorf("the log before it = %v, %v; want the 200 bytes it had", old, err)
	}
}
