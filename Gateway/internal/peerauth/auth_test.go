package peerauth

import (
	"errors"
	"os"
	"testing"
)

func TestUnavailableIdentityFailsClosed(t *testing.T) {
	if uid, err := Authorize(nil); uid != 0 || !errors.Is(err, os.ErrPermission) {
		t.Fatal("accepted a missing peer")
	}
	// Invalid values short-circuit before querying the console.
	for _, uid := range []uint32{0, ^uint32(0), ^uint32(1)} {
		if ConsoleUser(uid) {
			t.Fatalf("unexpected console uid %d", uid)
		}
	}
}
