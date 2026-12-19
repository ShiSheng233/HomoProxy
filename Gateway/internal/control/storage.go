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
	return os.Rename(f.Name(), filepath.Join(s.Dir, name))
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
	if _, err := parseSettings(value.Config, placeholderMAC(value.Config), stored.DHCP); err != nil {
		return stored, nil, err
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
