//go:build with_gvisor

package engine

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/json"
)

// Build the real sing-box network manager but start only our injected port
// monitor. Never start the router, a network probe, a VPN or a real link.
func TestPinnedMonitorForBothPacketSources(t *testing.T) {
	for _, tc := range []struct {
		name   string
		create func(func([]byte) error) *Engine
		local  bool
	}{{"gateway", New, false}, {"packet flow", NewPacketFlow, true}} {
		t.Run(tc.name, func(t *testing.T) {
			engine := tc.create(nil)
			engine.host = isolatedHost()
			const selected = "en7"
			var synthetic atomic.Pointer[net.Interface]
			port := &net.Interface{Name: selected, Index: 19, MTU: 1500, Flags: net.FlagUp | net.FlagBroadcast | net.FlagRunning}
			synthetic.Store(port)
			engine.host.lookup = func(name string) (*net.Interface, error) {
				if name != selected {
					t.Errorf("queried another interface %q", name)
				}
				if value := synthetic.Load(); value != nil {
					return value, nil
				}
				return nil, errors.New("disconnected")
			}
			engine.host.describe = func(nic net.Interface) (control.Interface, error) {
				addresses := []netip.Prefix{netip.MustParsePrefix("192.168.1.9/24"), netip.MustParsePrefix("2001:db8:1::9/64")}
				return control.InterfaceFromNetAddrs(nic, addresses), nil
			}
			cfg := strings.Replace(fixtureConfig, "memory-lan", selected, 1)
			instance, err := prepare(cfg, engine)
			if err != nil {
				t.Fatal(err)
			}
			defer instance.close()
			manager := instance.core.Network()
			monitor, ok := manager.InterfaceMonitor().(*portMonitor)
			if !ok || monitor == nil || manager.NetworkMonitor() != nil || manager.AutoDetectInterface() ||
				manager.DefaultOptions().BindInterface != selected || instance.platform.UnderNetworkExtension() != tc.local {
				t.Fatal("sing-box selected the native route probe or lost the explicit interface")
			}
			var events []int
			token := monitor.RegisterCallback(func(info *control.Interface, _ int) {
				index := 0
				if info != nil {
					index = info.Index
				}
				events = append(events, index)
			})
			monitor.RegisterMyInterface("utun9")
			names := monitor.MyInterfaces()
			names[0] = "en7"
			if !slices.Equal(monitor.MyInterfaces(), []string{"utun9"}) {
				t.Fatal("tunnel identity leaked or mutated")
			}
			check := func(index int) {
				t.Helper()
				err := monitor.refresh()
				selectedPort := monitor.DefaultInterface()
				available := manager.InterfaceFinder().Interfaces()
				if index == 0 {
					if err == nil || selectedPort != nil || len(available) != 0 {
						t.Fatal("missing link silently fell back to another route")
					}
					return
				}
				if err != nil || selectedPort == nil || selectedPort.Name != selected || selectedPort.Index != index ||
					len(available) != 1 || available[0].Index != index || len(available[0].Addresses) != 2 {
					t.Fatalf("unexpected interface snapshot: %v, %v", available, err)
				}
			}
			check(19)
			check(19)
			synthetic.Store(&net.Interface{Name: "utun9", Index: 42, Flags: port.Flags})
			check(0)
			synthetic.Store(nil)
			check(0)
			synthetic.Store(&net.Interface{Name: selected, Index: 20, Flags: port.Flags, MTU: 1500})
			check(20)
			if !slices.Equal(events, []int{19, 0, 20}) {
				t.Fatalf("got duplicate or missing link transitions: %v", events)
			}
			monitor.UnregisterCallback(token)
			if err := monitor.Start(); err != nil {
				t.Fatal(err)
			}
			var closeGroup sync.WaitGroup
			for range 4 {
				closeGroup.Go(func() {
					if err := monitor.Close(); err != nil {
						t.Error(err)
					}
				})
			}
			closeGroup.Wait()
			if monitor.DefaultInterface() != nil || !errors.Is(monitor.Start(), net.ErrClosed) {
				t.Fatal("closed monitor resumed")
			}
		})
	}
}

func TestRejectVirtualAndOverriddenEgress(t *testing.T) {
	for _, name := range []string{"", "en", "utun1", "utun", "lo0", "bridge0", "en0/1", "en0:1", "en 1", "EN0"} {
		if ethernetName(name) {
			t.Errorf("unexpected physical port %q", name)
		}
	}
	if !ethernetName("en0") || !ethernetName("en18") {
		t.Fatal("valid Ethernet names were rejected")
	}
	h := isolatedHost()
	// Decode options with the shipping registries only. In particular,
	// the remote rule set and DNS options below are never started.
	const base = `{"inbounds":[{"type":"tun","stack":"gvisor","mtu":1500,"address":["172.19.0.1/30"]}],
		"outbounds":[{"type":"direct","tag":"main"}],"dns":{"servers":[{"type":"udp","server":"192.0.2.53","tag":"up"}]},
		"route":{"default_interface":"memory-lan","auto_detect_interface":false}}`
	parse := func(raw string) option.Options {
		t.Helper()
		opts, err := json.UnmarshalExtendedContext[option.Options](include.Context(context.Background()), []byte(raw))
		if err != nil {
			t.Fatal(err)
		}
		return opts
	}
	for _, local := range []bool{false, true} {
		if err := h.validateManaged(parse(base), local); err != nil {
			t.Fatal(err)
		}
		for _, replacement := range [][2]string{
			{"memory-lan", "utun3"},
			{"memory-lan", ""},
			{`"auto_detect_interface":false`, `"auto_detect_interface":true`},
			{`"tag":"main"`, `"tag":"main","bind_interface":"utun9"`},
			{`"tag":"main"`, `"tag":"main","inet4_bind_address":"192.0.2.5"`},
			{`"tag":"up"`, `"tag":"up","bind_interface":"utun4"`},
			{`"type":"udp","server":"192.0.2.53"`, `"type":"local"`},
			{`"default_interface":"memory-lan"`, `"default_interface":"memory-lan","rule_set":[{"type":"remote","format":"binary","tag":"unit","url":"https://unit.test/rules.srs","http_client":{"bind_interface":"utun7"}}]`},
		} {
			changed := parse(strings.Replace(base, replacement[0], replacement[1], 1))
			if err := h.validateManaged(changed, local); err == nil {
				t.Errorf("local=%t: accepted %s", local, replacement[1])
			}
		}
		absent := parse(base)
		absent.DNS = nil
		if h.validateManaged(absent, local) == nil {
			t.Fatal("accepted implicit host DNS")
		}
	}
}
