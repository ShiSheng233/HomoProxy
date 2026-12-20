package worker

import (
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// Only the privileged parent can provision the container. The subscription
// never supplies a filesystem path, nor does a configuration check create one.
func prepareState(config string) error {
	if !strings.Contains(config, "tailscale") {
		return nil
	}
	var doc struct {
		Endpoints []struct{ Type string }
	}
	if err := json.Unmarshal([]byte(config), &doc); err != nil {
		return err
	}
	for _, ep := range doc.Endpoints {
		if ep.Type == "tailscale" {
			if unix.Getuid() != 0 || unix.Geteuid() != 0 {
				return unix.EPERM
			}
			return provisionState(tailscaleRoot, 0, nobody)
		}
	}
	return nil
}

func provisionState(root string, owner, child uint32) error {
	const flags = unix.O_CLOEXEC | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_RDONLY
	parent, err := unix.Open(filepath.Dir(root), flags, 0)
	if err != nil {
		return err
	}
	defer unix.Close(parent)
	// Open each component with O_NOFOLLOW. A previously existing object
	// must already have the exact ownership and mode, never repair it
	// by recursively chowning potentially untrusted worker data.
	for _, part := range []struct {
		name string
		uid  uint32
		mode uint32
	}{{filepath.Base(root), owner, 0711}, {"state", child, 0700}} {
		err := unix.Mkdirat(parent, part.name, 0700)
		created := err == nil
		if !created && !errors.Is(err, unix.EEXIST) {
			return err
		}
		fd, err := unix.Openat(parent, part.name, flags, 0)
		if err != nil {
			return err
		}
		defer unix.Close(fd)
		if created {
			if err := unix.Fchmod(fd, part.mode); err != nil {
				return err
			}
			if part.uid != owner {
				if err := unix.Fchown(fd, int(part.uid), int(part.uid)); err != nil {
					return err
				}
			}
		}
		var st unix.Stat_t
		if err := unix.Fstat(fd, &st); err != nil {
			return err
		}
		if st.Uid != part.uid || uint32(st.Mode)&07777 != part.mode {
			return unix.EPERM
		}
		parent = fd
	}
	return nil
}
