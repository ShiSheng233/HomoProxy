package engine

import (
	"errors"
	"fmt"
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/x/list"
)

// The service validates the chosen enN against vmnet's Ethernet list. Do
// not consult the system's default route here: starting a VPN changes it.
func physicalPort(name string) (*net.Interface, error) {
	if !ethernetName(name) {
		return nil, errors.New("invalid physical port")
	}
	return net.InterfaceByName(name)
}

func ethernetName(name string) bool {
	return len(name) >= 3 && len(name) <= 15 && strings.HasPrefix(name, "en") &&
		strings.Trim(name[2:], "0123456789") == ""
}

func (h host) port(name string) (*net.Interface, error) {
	if name == "" || strings.HasPrefix(strings.ToLower(name), "utun") {
		return nil, errors.New("a tunnel cannot be the physical egress")
	}
	nic, err := h.lookup(name)
	const required = net.FlagUp | net.FlagRunning | net.FlagBroadcast
	const excluded = net.FlagLoopback | net.FlagPointToPoint
	if err != nil || nic == nil || nic.Index <= 0 || nic.Name != name ||
		nic.Flags&required != required || nic.Flags&excluded != 0 {
		return nil, fmt.Errorf("outbound interface %q is unavailable", name)
	}
	return nic, nil
}

// sing-tun's Darwin Network Extension monitor dials a remote address to
// discover the default route. Only the selected physical port matters here.
// Reconcile local link state and addresses, without generating a packet or
// opening a routing socket in the extension or the unprivileged worker.
type portMonitor struct {
	name    string
	host    host
	publish func([]control.Interface)
	current atomic.Pointer[control.Interface]

	lifecycle sync.Mutex
	stop      chan struct{}
	done      chan struct{}
	closed    bool

	mu        sync.Mutex
	callbacks list.List[tun.DefaultInterfaceUpdateCallback]
	owned     []string
}

var _ tun.DefaultInterfaceMonitor = (*portMonitor)(nil)

func (m *portMonitor) Start() error {
	m.lifecycle.Lock()
	defer m.lifecycle.Unlock()
	if m.closed {
		return net.ErrClosed
	}
	if m.stop != nil {
		return nil
	}
	if m.publish == nil || m.host.describe == nil {
		return errors.New("physical port monitor is not initialized")
	}
	if err := m.refresh(); err != nil {
		return err
	}
	m.stop = make(chan struct{})
	m.done = make(chan struct{})
	go func() {
		defer close(m.done)
		ticker := time.NewTicker(2 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-m.stop:
				return
			case <-ticker.C:
				_ = m.refresh()
			}
		}
	}()
	return nil
}

func (m *portMonitor) Close() error {
	m.lifecycle.Lock()
	if !m.closed && m.stop != nil {
		close(m.stop)
	}
	m.closed = true
	done := m.done
	m.lifecycle.Unlock()
	if done != nil {
		<-done
	}
	m.current.Store(nil)
	return nil
}

// Called by the sole watcher. Publish an empty set on loss. sing-box then
// pauses the bound path and resumes it when that same port comes back.
func (m *portMonitor) refresh() error {
	var next *control.Interface
	nic, err := m.host.port(m.name)
	if err == nil {
		var info control.Interface
		info, err = m.host.describe(*nic)
		if err == nil {
			if info.Name != m.name || info.Index != nic.Index {
				err = errors.New("physical interface changed during lookup")
			} else {
				next = &info
			}
		}
	}
	old := m.current.Load()
	if old == nil && next == nil || old != nil && next != nil && old.Equals(*next) {
		return err
	}
	m.current.Store(next)
	if next != nil {
		m.publish([]control.Interface{*next})
	} else {
		m.publish(nil)
	}
	m.mu.Lock()
	callbacks := m.callbacks.Array()
	m.mu.Unlock()
	for _, callback := range callbacks {
		callback(next, 0)
	}
	return err
}

func (m *portMonitor) DefaultInterface() *control.Interface { return m.current.Load() }
func (*portMonitor) OverrideAndroidVPN() bool               { return false }
func (*portMonitor) AndroidVPNEnabled() bool                { return false }

func (m *portMonitor) RegisterCallback(callback tun.DefaultInterfaceUpdateCallback) *list.Element[tun.DefaultInterfaceUpdateCallback] {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.callbacks.PushBack(callback)
}

func (m *portMonitor) UnregisterCallback(element *list.Element[tun.DefaultInterfaceUpdateCallback]) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.callbacks.Remove(element)
}

func (m *portMonitor) RegisterMyInterface(name string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !slices.Contains(m.owned, name) {
		m.owned = append(m.owned, name)
	}
}

func (m *portMonitor) MyInterfaces() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return slices.Clone(m.owned)
}
