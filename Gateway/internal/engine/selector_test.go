//go:build with_gvisor

package engine

import (
	"errors"
	"net"
	"strings"
	"testing"
)

func TestCanSwitchSelectorOneDefaultOnly(t *testing.T) {
	const from, to = `"default":"alpha"`, `"default":"beta"`
	before := fixtureConfig
	after := strings.Replace(before, from, to, 1)
	implicit := strings.Replace(before, ","+from, "", 1)
	if !CanSwitchSelector(before, after) || !CanSwitchSelector(implicit, after) ||
		!CanSwitchSelector(after, before) || CanSwitchSelector(after, implicit) {
		t.Fatal("incorrect selector transition with implicit or explicit defaults")
	}
	for _, tc := range []struct{ name, old, next string }{
		{"no change", before, before},
		{"only whitespace", before, " " + before},
		{"unknown target", before, strings.Replace(after, to, `"default":"missing"`, 1)},
		{"empty target", before, strings.Replace(after, to, `"default":""`, 1)},
		{"null target", before, strings.Replace(after, to, `"default":null`, 1)},
		{"null prior", strings.Replace(before, from, `"default":null`, 1), after},
		{"renamed group", before, strings.Replace(after, `"proxy"`, `"other"`, 1)},
		{"reordered choices", before, strings.Replace(after, `["alpha","beta"]`, `["beta","alpha"]`, 1)},
		{"changed policy", before, strings.Replace(after, `"outbound":"beta"`, `"outbound":"alpha"`, 1)},
		{"changed mtu", before, strings.Replace(after, "1500", "1400", 1)},
		{"changed dns", before, strings.Replace(after, "192.168.1.100", "192.168.1.101", 1)},
		{"automatic group", strings.Replace(before, "selector", "urltest", 1), strings.Replace(after, "selector", "urltest", 1)},
		{"tag collision", strings.Replace(before, `"tag":"beta"`, `"tag":"alpha"`, 1), strings.Replace(after, `"tag":"beta"`, `"tag":"alpha"`, 1)},
		{"duplicate default", before, strings.Replace(after, to, from+","+to, 1)},
		{"duplicate nested key", before, strings.Replace(after, `"mtu":1500`, `"mtu":1400,"mtu":1500`, 1)},
		{"case variant", before, strings.Replace(after, to, `"Default":"beta"`, 1)},
		{"trailing document", before, after + "{}"},
		{"unknown root", strings.Replace(before, `"log"`, `"other"`, 1), strings.Replace(after, `"log"`, `"other"`, 1)},
		{"unknown protocol", strings.Replace(before, `"direct"`, `"unknown"`, 1), strings.Replace(after, `"direct"`, `"unknown"`, 1)},
		{"malformed", before, `{"outbounds":[1,null,false]}`},
		{"malformed root", `null`, `{}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if CanSwitchSelector(tc.old, tc.next) {
				t.Fatal("unsafe change accepted as a selector switch")
			}
		})
	}
	for _, extra := range []string{`"unknown":true,`, `"default":null,`, `"interrupt_exist_connections":"true",`} {
		const key = `"tag":"proxy",`
		if CanSwitchSelector(strings.Replace(before, key, key+extra, 1), strings.Replace(after, key, key+extra, 1)) {
			t.Fatal("unsafe selector shape accepted")
		}
	}
	const marker = `"outbounds":[{`
	const other = `"outbounds":[{"type":"selector","tag":"streaming","outbounds":["alpha","beta"],"default":"alpha"},{`
	two := strings.Replace(before, marker, other, 1)
	if CanSwitchSelector(two, strings.ReplaceAll(two, from, to)) {
		t.Fatal("two changed defaults entered the single-selector path")
	}
}

func TestLiveSelectorKeepsExistingTCP(t *testing.T) {
	for _, implicit := range []bool{false, true} {
		name := "explicit"
		initial := fixtureConfig
		if implicit {
			name = "implicit"
			initial = strings.Replace(initial, `,"default":"alpha"`, "", 1)
		}
		t.Run(name, func(t *testing.T) {
			f := newPacketFixture(t, New, initial)
			original := f.active.Load()
			dst := "203.0.113.17"
			stream := f.dial(t, "tcp", "192.168.1.10", dst, 9000)
			other := f.dial(t, "tcp", "192.168.1.11", dst, 9001)
			echo(t, stream, []byte("existing selected connection"))
			echo(t, other, []byte("another device"))
			next := strings.Replace(fixtureConfig, `"default":"alpha"`, `"default":"beta"`, 1)
			// A live edit must still consult the host binding policy.
			lookup := f.host.lookup
			f.host.lookup = func(string) (*net.Interface, error) { return nil, errors.New("interface offline") }
			if err := f.StartOrReload(next); err == nil || f.active.Load() != original ||
				original.config != initial || f.Snapshot().CurrentNode != "alpha" {
				t.Fatal("failed validation changed the live selector or its cached configuration")
			}
			f.host.lookup = lookup
			if err := f.StartOrReload(next); err != nil {
				t.Fatal(err)
			}
			if f.active.Load() != original || original.config != next || f.Snapshot().CurrentNode != "beta" {
				t.Fatal("a selector edit replaced the packet engine or failed to update its cached configuration")
			}
			echo(t, stream, []byte("old path still open"))
			echo(t, other, []byte("other device uninterrupted"))
			fresh := f.dial(t, "tcp", "192.168.1.10", dst, 9002)
			echo(t, fresh, []byte("new path"))
			s := f.Snapshot()
			if len(s.Connections) != 3 || s.TCPConnections != 3 || s.Connections[0].Outbound != "beta" ||
				s.Connections[1].Outbound != "beta" || s.Connections[2].Outbound != "alpha" {
				t.Fatalf("old and new sessions did not retain their respective routes: %+v", s.Connections)
			}
			if err := f.StartOrReload(fixtureConfig); err != nil || f.active.Load() != original || f.Snapshot().CurrentNode != "alpha" {
				t.Fatalf("could not reverse selection on the same instance: %v", err)
			}
			echo(t, fresh, []byte("previous selection remains open"))
			changed := strings.Replace(fixtureConfig, `"mtu":1500`, `"mtu":1400`, 1)
			if err := f.StartOrReload(changed); err != nil || f.active.Load() == original {
				t.Fatalf("ordinary configuration change skipped full replacement: %v", err)
			}
		})
	}
}
