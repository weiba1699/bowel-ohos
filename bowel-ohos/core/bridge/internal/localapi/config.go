// Package localapi owns the controller settings shared by the app and :vpn.
package localapi

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"time"
)

const Address = "127.0.0.1:19090"

var errInvalidControllerKey = errors.New("invalid local controller key")

// Read again on each handshake. No fallback to a subscription's API settings.
func Secret(dir string) (string, error) {
	b, err := os.ReadFile(filepath.Join(dir, "controller.key"))
	if err != nil {
		return "", err
	}
	if _, err := hex.DecodeString(string(b)); err != nil || len(b) != 64 {
		return "", errInvalidControllerKey
	}
	return string(b), nil
}

// Configure also upgrades a cached pre-migration config on a headless start.
func Configure(dir string, cfg map[string]any) error {
	key, err := configureSecret(dir)
	if err != nil {
		return err
	}
	cfg["external-controller"], cfg["secret"] = Address, key
	delete(cfg, "external-controller-tls")
	delete(cfg, "external-controller-pipe")
	delete(cfg, "external-controller-unix") // supplied by the extension
	return nil
}

func configureSecret(dir string) (string, error) {
	path := filepath.Join(dir, "controller.key")
	deadline := time.Now().Add(2 * time.Second)
	for {
		key, err := Secret(dir)
		if err == nil {
			return key, nil
		}
		if !os.IsNotExist(err) && !errors.Is(err, errInvalidControllerKey) {
			return "", err
		}
		if os.IsNotExist(err) {
			key, err = createSecret(path)
			if err == nil {
				return key, nil
			}
			if !os.IsExist(err) {
				return "", err
			}
		}
		if time.Now().After(deadline) {
			return "", errors.New("local controller key creation timed out")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func createSecret(path string) (string, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	key := hex.EncodeToString(raw[:])
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return "", err
	}
	if _, err = f.WriteString(key); err != nil {
		_ = f.Close()
		_ = os.Remove(path)
		return "", err
	}
	if err = f.Close(); err != nil {
		_ = os.Remove(path)
		return "", err
	}
	return key, nil
}
