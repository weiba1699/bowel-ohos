package main

import (
	"os"
	"sync"
)

// rotatingFile is the log's file: one it starts over when it reaches max,
// keeping the one before it as path+".1". A phone runs this core for days
// with a log line for every connection, and a file that only grows fills
// the app's storage and slows every write down with it.
type rotatingFile struct {
	mu   sync.Mutex
	path string
	max  int64
	f    *os.File
	size int64
}

// openRotating opens path for appending, rotating it first when what is
// there is already max long.
func openRotating(path string, max int64) (*rotatingFile, error) {
	r := &rotatingFile{path: path, max: max}
	if err := r.open(); err != nil {
		return nil, err
	}
	return r, nil
}

func (r *rotatingFile) open() error {
	if st, err := os.Stat(r.path); err == nil && st.Size() >= r.max {
		r.rotate()
	}
	f, err := os.OpenFile(r.path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	r.f, r.size = f, 0
	if st, err := f.Stat(); err == nil {
		r.size = st.Size()
	}
	return nil
}

// rotate moves the file aside, dropping the one already there.
func (r *rotatingFile) rotate() {
	if r.f != nil {
		_ = r.f.Close()
		r.f = nil
	}
	_ = os.Remove(r.path + ".1")
	_ = os.Rename(r.path, r.path+".1")
}

func (r *rotatingFile) Write(p []byte) (int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.f == nil {
		if err := r.open(); err != nil {
			return len(p), nil // a log that cannot be written must not stop the core
		}
	}
	n, err := r.f.Write(p)
	r.size += int64(n)
	if r.size >= r.max {
		r.rotate()
		_ = r.open()
	}
	return n, err
}

func (r *rotatingFile) Close() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.f == nil {
		return nil
	}
	err := r.f.Close()
	r.f = nil
	return err
}
