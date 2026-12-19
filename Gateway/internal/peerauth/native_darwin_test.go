//go:build darwin && cgo

package peerauth

import (
	"context"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// Only Apple's requirement-language parser runs for real. The test replaces
// all socket, process, certificate validation and console-user lookups.
func TestSyntheticClientIdentities(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
	defer cancel()
	path := filepath.Join(t.TempDir(), "offline-signing")
	build := exec.CommandContext(ctx, "/usr/bin/xcrun", "clang", "-fno-modules", "-Wall", "-Wextra", "-Werror",
		"-mmacosx-version-min=26.0", "testdata/offline.c", "-framework", "CoreFoundation", "-framework", "Security", "-o", path)
	if b, err := build.CombinedOutput(); err != nil {
		t.Fatalf("compile offline identities: %v\n%s", err, b)
	}
	if b, err := exec.CommandContext(ctx, path).CombinedOutput(); err != nil {
		t.Fatalf("verify offline identities: %v\n%s", err, b)
	}
}
