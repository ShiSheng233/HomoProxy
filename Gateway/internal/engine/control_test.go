//go:build with_gvisor

package engine

import (
	"errors"
	"net"
	"net/netip"
	"strings"
	"testing"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	M "github.com/sagernet/sing/common/metadata"
)

func TestCheckWithoutStartingService(t *testing.T) {
	valid := `{"dns":{"servers":[{"type":"hosts","tag":"offline","path":"/dev/null"}]},
		"outbounds":[{"type":"direct","tag":"local"}],"route":{"final":"local"}}`
	if err := Check(valid); err != nil {
		t.Fatal(err)
	}
	for _, invalid := range []string{"", `{"unknown_field":true}`, strings.Replace(valid, `"final":"local"`, `"final":"missing"`, 1)} {
		if Check(invalid) == nil {
			t.Error("invalid sing-box options accepted")
		}
	}
	if _, err := NewTunnel(-1); err == nil {
		t.Error("accepted a missing file descriptor")
	}
}

func TestReloadDoesNotLoseWorkingConfiguration(t *testing.T) {
	f := newFixture(t)
	conn := f.dial(t, "tcp", "192.168.1.10", "203.0.113.88", 4444)
	echo(t, conn, []byte("first"))
	if err := f.Select("proxy", "beta"); err != nil {
		t.Fatal(err)
	}
	if err := f.Select("proxy", "bad"); err == nil {
		t.Fatal("accepted an unknown candidate")
	}
	if err := f.Select("alpha", "beta"); err == nil {
		t.Fatal("a regular node must not be selectable as a group")
	}
	s := f.Snapshot()
	if s.CurrentNode != "beta" || len(s.Groups) != 1 || s.Groups[0].Selected != "beta" ||
		s.Groups[0].SelectedUDP != "beta" || len(s.Groups[0].Candidates) != 2 || s.LastError == "" {
		t.Fatalf("selection not preserved: %+v", s)
	}
	s.Groups[0].Candidates[0] = "invalid"
	if f.Snapshot().Groups[0].Candidates[0] != "alpha" {
		t.Fatal("snapshot shares live selector storage")
	}
	for _, change := range [][2]string{
		{`"default":"alpha"`, `"default":"missing"`},
		{`"auto_route":false`, `"auto_route":true`},
		{`"stack":"gvisor"`, `"stack":"system"`},
		{`"mtu":1500`, `"mtu":576`},
		{"192.168.1.2/24", "192.168.1.2/32"},
		{"memory-lan", "missing-interface"},
		{"memory-lan", "utun0"},
		{`"default_interface":"memory-lan"`, `"auto_detect_interface":true`},
	} {
		if err := f.StartOrReload(strings.Replace(fixtureConfig, change[0], change[1], 1)); err == nil {
			t.Fatalf("invalid change succeeded: %v", change)
		}
		if s := f.Snapshot(); !s.Running || s.CurrentNode != "beta" || s.LastError == "" {
			t.Fatalf("invalid change displaced the active instance: %+v", s)
		}
	}
	echo(t, conn, []byte("second"))
	awaitStats(t, f.Engine, func(s Snapshot) bool { return s.UploadBytes == 11 && s.DownloadBytes == 11 })
	if err := f.StartOrReload(strings.Replace(fixtureConfig, `"default":"alpha"`, `"default":"beta"`, 1)); err != nil {
		t.Fatal(err)
	}
	if s := f.Snapshot(); s.CurrentNode != "beta" || s.LastError != "" || s.UploadBytes != 11 || s.DownloadBytes != 11 {
		t.Fatalf("new instance did not preserve counters: %+v", s)
	}
	echo(t, f.dial(t, "udp", "192.168.1.10", "203.0.113.88", 4444), []byte("third"))
	awaitStats(t, f.Engine, func(s Snapshot) bool { return s.UploadBytes == 16 && s.DownloadBytes == 16 })
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	if f.Snapshot().Running || !errors.Is(f.Input(nil), ErrNotRunning) ||
		!errors.Is(f.StartOrReload(fixtureConfig), net.ErrClosed) || f.Close() != nil {
		t.Fatal("closed gateway accepted requests or could not be closed twice")
	}
}

func TestDropMalformedAndNonUnicastInput(t *testing.T) {
	f := newFixture(t)
	for _, packet := range [][]byte{
		nil, {0x45}, {0x60}, {0x75},
		{0x45, 0, 0, 21, 0, 0, 0, 0, 64, 1, 0, 0, 192, 168, 1, 10, 1, 2, 3, 4},
		{0x45, 0, 0, 20, 0, 0, 0, 0, 64, 1, 0, 0, 192, 168, 1, 10, 192, 168, 1, 255},
		{0x45, 0, 0, 20, 0, 0, 0, 0, 64, 1, 0, 0, 192, 168, 1, 10, 224, 0, 0, 1},
		{0x45, 0, 0, 20, 0, 0, 0, 0, 64, 1, 0, 0, 192, 168, 1, 10, 127, 0, 0, 1},
	} {
		if err := f.Input(packet); !errors.Is(err, ErrInvalidPacket) {
			t.Fatalf("invalid packet was not rejected: %x: %v", packet, err)
		}
	}
}

func TestBoundedHistoryAndIdempotentClose(t *testing.T) {
	var a accounting
	m := adapter.InboundContext{
		Source:      M.SocksaddrFrom(netip.MustParseAddr("192.168.0.1"), 3000),
		Destination: M.SocksaddrFrom(netip.MustParseAddr("203.0.113.1"), 443),
		Domain:      "unit.test", Network: "tcp",
	}
	out := &echoOutbound{outbound.NewAdapter("echo", "test", []string{"tcp"}, nil)}
	for i := 0; i < recentLimit+17; i++ {
		r := a.begin(m, out, nil)
		r.upload(1)
		r.download(2)
		r.finish()
		r.finish()
	}
	s := a.snapshot()
	if len(s.Connections) != recentLimit || s.Connections[0].ID != recentLimit+17 ||
		s.Connections[recentLimit-1].ID != 18 || s.Connections[0].Active ||
		s.TCPConnections != 0 || s.UploadBytes != recentLimit+17 || s.DownloadBytes != 2*(recentLimit+17) ||
		len(s.Devices) != 1 || s.Devices[0].TCPConnections != 0 {
		t.Fatal("history eviction lost totals or double-counted closures")
	}
}
