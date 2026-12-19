//go:build darwin && cgo

package vmbridge

import (
	"context"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

func TestVMNetErrors(t *testing.T) {
	if statusError("test", 1000) != nil ||
		!errors.Is(statusError("test", 1010), os.ErrPermission) ||
		!errors.Is(statusError("test", 1005), os.ErrPermission) ||
		!errors.Is(statusError("test", -2), net.ErrClosed) ||
		!errors.Is(statusError("test", -1), os.ErrDeadlineExceeded) ||
		!errors.Is(statusError("test", -4), ErrEnumeration) ||
		!errors.Is(statusError("test", 1004), ErrNotReady) ||
		!errors.Is(statusError("test", 1009), ErrSharingBusy) {
		t.Fatal("incorrect vmnet status mapping")
	}
}

// The separate executable deliberately does NOT link vmnet.framework. All
// vmnet calls and physical-interface lookups are replaced at compile time.
func TestNativeWithInMemorySDK(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	path := filepath.Join(t.TempDir(), "offline-bridge")
	cmd := exec.CommandContext(ctx, "/usr/bin/xcrun", "clang", "-fblocks", "-fobjc-arc", "-fno-modules",
		"-Wall", "-Wextra", "-Werror", "-mmacosx-version-min=26.0", "testdata/offline.m",
		"-framework", "Foundation", "-framework", "SystemConfiguration", "-framework", "CoreFoundation", "-o", path)
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("build offline SDK: %v\n%s", err, output)
	}
	if output, err := exec.CommandContext(ctx, path).CombinedOutput(); err != nil {
		t.Fatalf("offline SDK: %v\n%s", err, output)
	}
}
