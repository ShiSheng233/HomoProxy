package worker

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"dev.shisheng.homoproxy/gateway/api"
	"dev.shisheng.homoproxy/gateway/internal/engine"
	"dev.shisheng.homoproxy/gateway/internal/wire"
)

func TestPrivateStateUnderTestDirectory(t *testing.T) {
	uid := uint32(os.Getuid())
	dir := t.TempDir()
	root := filepath.Join(dir, "container")
	for range 2 {
		if err := provisionState(root, uid, uid); err != nil {
			t.Fatal(err)
		}
	}
	state := filepath.Join(root, "state")
	if !privateDirectory(root, uid, 0711, false) || !privateDirectory(state, uid, 0700, false) {
		t.Fatal("unexpected state permissions")
	}
	if err := os.Chmod(state, 0755); err != nil || provisionState(root, uid, uid) == nil {
		t.Fatal("accepted existing nonprivate state")
	}
	if err := os.Rename(state, state+"-real"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(dir, state); err != nil || provisionState(root, uid, uid) == nil {
		t.Fatal("followed child symlink")
	}
	alias := filepath.Join(dir, "alias")
	if err := os.Symlink(root, alias); err != nil || provisionState(alias, uid, uid) == nil {
		t.Fatal("followed root symlink")
	}
}

func TestEndpointPrivateNamesAndLoginMessage(t *testing.T) {
	// Path calculation only. The test never opens or creates a directory.
	tag, host := "../../SecretMarker", "https://control.example"
	state, inbox := tailscalePaths(tag, host)
	if state == inbox {
		t.Fatal("Taildrop and credentials share a directory")
	}
	for _, name := range []string{state, inbox} {
		if filepath.Dir(name) != filepath.Join(tailscaleRoot, "state") ||
			strings.Contains(name, "SecretMarker") || strings.Contains(name, host) {
			t.Fatal("a subscription controlled a state path")
		}
	}
	same, _ := tailscalePaths(tag, host)
	otherTag, _ := tailscalePaths(tag+"2", host)
	otherServer, _ := tailscalePaths(tag, "https://other.example")
	if same != state || otherTag == state || otherServer == state {
		t.Fatal("endpoint identity was not stable and isolated")
	}
	const link = "https://login.tailscale.com/a/Example"
	traffic := wire.Traffic(engine.Snapshot{TailscaleLoginURL: link, Tailscale: []*api.TailscaleNetwork{{Tag: "mesh"}}})
	if traffic.GetTailscaleLoginUrl() != link || len(traffic.Tailscale) != 1 || traffic.Tailscale[0].Tag != "mesh" {
		t.Fatal("pending login link missing from the authenticated response")
	}
}
