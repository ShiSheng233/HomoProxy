//go:build race && arm64

package engine

import (
	"testing"

	gvsync "github.com/sagernet/gvisor/pkg/sync"
)

// gVisor uses this operation when putting an idle TCP processor to sleep.
// Both paths must have the same semantics as atomic.CompareAndSwapUintptr.
func TestGVisorSleeperCompareAndSwap(t *testing.T) {
	value := uintptr(1)
	if !gvsync.RaceUncheckedAtomicCompareAndSwapUintptr(&value, 1, 42) || value != 42 {
		t.Fatalf("gVisor cannot park a TCP processor (compare-and-swap left %d)", value)
	}
	if gvsync.RaceUncheckedAtomicCompareAndSwapUintptr(&value, 1, 67) || value != 42 {
		t.Fatal("gVisor changed an unrelated wakeup")
	}
}
