package control

import (
	"bytes"
	"crypto/sha256"
	"encoding/gob"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"google.golang.org/protobuf/proto"
)

// Settings and leases have independent durability boundaries. A frequent lease
// update must never have to write the subscription credentials again.
type serviceState struct {
	Owner         uint32
	Profile       []byte // a serialized, bounded Change
	Enabled, DHCP bool
	History       []event
	LastAlive     int64
	Unclean       bool
}
type event struct {
	Time                     int64
	Level, Category, Message string
}

type Storage struct{ Dir string }

func (s Storage) read(name string, out any) error {
	f, err := os.Open(filepath.Join(s.Dir, name))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > 16<<20 || info.Mode().Perm()&0077 != 0 {
		return errors.New("unexpected local state permissions or size")
	}
	return gob.NewDecoder(io.LimitReader(f, 16<<20)).Decode(out)
}

func (s Storage) write(name string, value any) error {
	var data bytes.Buffer
	if err := gob.NewEncoder(&data).Encode(value); err != nil {
		return err
	}
	if data.Len() > 16<<20 {
		return errors.New("saved state too large")
	}
	f, err := os.CreateTemp(s.Dir, ".pending-")
	if err != nil {
		return err
	}
	defer func() { _ = f.Close(); _ = os.Remove(f.Name()) }()
	if _, err = f.Write(data.Bytes()); err != nil {
		return err
	}
	if err = f.Sync(); err != nil {
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	if err = os.Rename(f.Name(), filepath.Join(s.Dir, name)); err != nil {
		return err
	}
	return s.syncDirectory()
}

func leaseKey(cfg *pb.Settings) string {
	// Do not forget live leases just because the VM address changed.
	ip, err := parseSettings(cfg, placeholderMAC(cfg), false)
	if err != nil {
		return ""
	}
	sum := sha256.Sum256([]byte(cfg.Port + "|" + ip.Prefix.String() + "|" + cfg.Router))
	return fmt.Sprintf("leases-%x", sum[:12])
}

// Only for validating drafts before macOS has assigned a virtual hardware address.
func placeholderMAC(c *pb.Settings) lan.MAC {
	for n := 0; n <= 512; n++ {
		m := lan.MAC{2, 0, 0, 0, byte(n >> 8), byte(n)}
		if _, ok := c.GetDevices()[m.String()]; !ok {
			return m
		}
	}
	return lan.MAC{}
}

func (s Storage) loadProfile() (serviceState, *pb.Change, error) {
	var stored serviceState
	if err := s.read("state", &stored); err != nil {
		return stored, nil, err
	}
	if len(stored.Profile) == 0 {
		if stored.Enabled || stored.DHCP || stored.Owner != 0 {
			return stored, nil, errors.New("incomplete saved settings")
		}
		return stored, &pb.Change{}, nil
	}
	var value pb.Change
	if err := proto.Unmarshal(stored.Profile, &value); err != nil || value.Config == nil || value.Revision < 1 || stored.Owner == 0 {
		return stored, nil, errors.New("invalid saved settings")
	}
	if value.LocalOnly {
		if !validLocalOnly(value.Config) || stored.Enabled || stored.DHCP {
			return stored, nil, errors.New("invalid standalone settings")
		}
	} else if _, err := parseSettings(value.Config, placeholderMAC(value.Config), stored.DHCP); err != nil {
		return stored, nil, err
	}
	// A stale "enabled" bit by itself cannot restart a DHCP responder.
	if stored.DHCP {
		var permit string
		if s.read("dhcp-armed", &permit) != nil || permit != permitKey(&value, stored.Owner) {
			stored.DHCP = false
		}
	}
	return stored, &value, nil
}

func (s Storage) loadLeases(key string, now time.Time) (lan.State, error) {
	var leases lan.State
	if key == "" {
		return leases, errors.New("missing network identity")
	}
	if err := s.read(key, &leases); err != nil {
		return leases, err
	}
	active := leases.Leases[:0]
	for _, l := range leases.Leases {
		if now.Before(l.Expires) {
			active = append(active, l)
		}
	}
	leases.Leases = active
	return leases, nil
}

// An independent permit can be unlinked even on a full volume. On a stop
// request revoke it before trying to replace the larger configuration.
func permitKey(change *pb.Change, owner uint32) string {
	c := change.GetConfig()
	return fmt.Sprintf("%d|%s|%s|%s", owner, leaseKey(c), c.GetHost(), c.GetVm())
}
func (s Storage) disarm() error {
	err := os.Remove(filepath.Join(s.Dir, "dhcp-armed"))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	return s.syncDirectory()
}
func (s Storage) syncDirectory() error {
	d, err := os.Open(s.Dir)
	if err != nil {
		return err
	}
	defer d.Close()
	if err = d.Sync(); errors.Is(err, syscall.EINVAL) || errors.Is(err, syscall.ENOTSUP) {
		return nil
	}
	return err
}
