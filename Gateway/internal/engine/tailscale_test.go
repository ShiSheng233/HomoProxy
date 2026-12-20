package engine

import (
	"fmt"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/sagernet/tailscale/ipn"
	"github.com/sagernet/tailscale/ipn/ipnstate"
	"github.com/sagernet/tailscale/net/netcheck"
	"github.com/sagernet/tailscale/tailcfg"
	"github.com/sagernet/tailscale/types/key"
	"google.golang.org/protobuf/proto"
)

func TestCachedDERPReportDoesNotExposeNetworkEndpoints(t *testing.T) {
	if relayReport(nil, nil) != nil || relayReport(new(netcheck.Report), nil) != nil {
		t.Fatal("fabricated a network check")
	}
	now := time.Unix(1800000054, 0)
	sample := &netcheck.Report{
		Now: now, UDP: true, IPv4: true, GlobalV4: netip.MustParseAddrPort("203.0.113.99:41111"),
		RegionLatency:   map[int]time.Duration{1: 32 * time.Millisecond, 3: 431 * time.Microsecond, 5: 0, 7: 32 * time.Millisecond},
		RegionV4Latency: map[int]time.Duration{3: 431 * time.Microsecond},
	}
	regions := &tailcfg.DERPMap{Regions: map[int]*tailcfg.DERPRegion{
		1: {RegionCode: "nrt", RegionName: "Tokyo"},
		3: {RegionCode: "hkg", RegionName: "Hong Kong"},
		7: {RegionCode: "203.0.113.1:443", RegionName: "https://private.example"},
	}}
	r := relayReport(sample, regions)
	if r.CheckedAt != now.Unix() || !r.Udp || !r.Ipv4 || r.Ipv6 || r.MappingVaries != nil ||
		len(r.Regions) != 3 || r.Regions[0].Code != "hkg" || r.Regions[0].LatencyUs != 431 ||
		r.Regions[0].V4Us != 431 || r.Regions[0].V6Us != 0 || r.Regions[1].Name != "Tokyo" || r.Regions[2].Id != 7 {
		t.Fatal("inaccurate region projection")
	}
	if b, err := proto.Marshal(r); err != nil || strings.Contains(string(b), "private.example") || strings.Contains(string(b), "203.0.113.") {
		t.Fatal("exposed private metadata")
	}
	sample.MappingVariesByDestIP.Set(false)
	if v := relayReport(sample, nil); v.MappingVaries == nil || *v.MappingVaries || v.Regions[0].Code != "" {
		t.Fatal("unknown and false values not distinguished")
	}
}

type localStatusFixture struct {
	status *ipnstate.Status
	prefs  ipn.Prefs
	reads  int
}

func (b *localStatusFixture) Status() *ipnstate.Status { b.reads++; return b.status }
func (b *localStatusFixture) Prefs() ipn.PrefsView     { return b.prefs.View() }

func TestTailscaleStatusActivePathsOnly(t *testing.T) {
	for _, tc := range []struct {
		active                             bool
		address, peer, relay, path, region string
	}{
		{true, "203.0.113.1:9999", "", "hkg", "direct", ""},
		{true, "", "100.64.1.5:9999:vni:9", "sha", "peer-relay", ""},
		{true, "", "", "lhr", "derp", "lhr"},
		{true, "", "", "", "", ""},
		{true, "203.0.113.1:9999", "peer", "lhr", "", ""},
		{false, "203.0.113.1:9999", "", "lhr", "", ""},
		{false, "", "", "lhr", "", ""},
		{true, "", "", "203.0.113.1:9999", "", ""},
	} {
		status := &ipnstate.PeerStatus{Active: tc.active, CurAddr: tc.address, PeerRelay: tc.peer, Relay: tc.relay}
		if path, region := peerPath(status); path != tc.path || region != tc.region {
			t.Fatalf("incorrect active transport: %s %s", path, region)
		}
	}
}

func TestTailscaleStatusProjectionAndExpiry(t *testing.T) {
	const login = "https://login.tailscale.com/a/PrivateExample"
	now := time.Unix(1800000123, 0)
	ip := netip.MustParseAddr
	status := &ipnstate.Status{
		BackendState: "Running", AuthURL: login,
		CurrentTailnet: &ipnstate.TailnetStatus{Name: "Family"},
		Self:           &ipnstate.PeerStatus{HostName: "Mac", Relay: "sfo", TailscaleIPs: []netip.Addr{ip("100.64.2.1")}},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{{}: {
			HostName: "Laptop", OS: "macOS", Relay: "nrt", Online: true, Active: true, ExitNode: true,
			CurAddr: "203.0.113.8:1234", PeerAPIURL: []string{"http://192.0.2.3:9090"},
			TailscaleIPs: []netip.Addr{ip("100.64.2.3")}, LastSeen: now,
		}},
	}
	backend := &localStatusFixture{status: status}
	backend.prefs.AdvertiseRoutes = []netip.Prefix{netip.MustParsePrefix("192.168.1.0/24"),
		netip.MustParsePrefix("0.0.0.0/0"), netip.MustParsePrefix("::/0")}
	cache := tailnetCache{sources: []tailnetSource{{tag: "mesh", backend: backend}}}
	data, auth := cache.snapshot(now)
	if auth != "" || len(data) != 1 || data[0].Network != "Family" || data[0].HomeDerp != "sfo" ||
		data[0].ExitNode != "Laptop" || data[0].TotalPeers != 1 || len(data[0].Peers) != 1 ||
		len(data[0].AdvertisedRoutes) != 1 || !data[0].AdvertiseExitNode || data[0].Addresses[0] != "100.64.2.1" {
		t.Fatal("incomplete state or stale login")
	}
	peer := data[0].Peers[0]
	if peer.Path != "direct" || peer.Derp != "" || peer.LastSeen != now.Unix() || !peer.Online || !peer.Active {
		t.Fatal("home relay was confused with actual peer path")
	}
	raw, err := proto.Marshal(data[0])
	if err != nil || strings.Contains(string(raw), "203.0.113.") || strings.Contains(string(raw), "9090") ||
		strings.Contains(string(raw), login) || strings.Contains(string(raw), "nrt") {
		t.Fatal("status exposed a WAN address, private service URL or login")
	}
	peer.Name = "caller mutation"
	status.BackendState = "NeedsLogin"
	data, auth = cache.snapshot(now.Add(time.Second))
	if backend.reads != 1 || auth != "" || data[0].Peers[0].Name != "Laptop" {
		t.Fatal("cache was not isolated or read backend too frequently")
	}
	data, auth = cache.snapshot(now.Add(tailnetRefresh))
	if backend.reads != 2 || auth != login || data[0].Peers[0].Path != "" {
		t.Fatal("cache did not expire or reported an inactive transport")
	}
	status.BackendState = "Running"
	_, auth = cache.snapshot(now.Add(2 * tailnetRefresh))
	if auth != "" {
		t.Fatal("login URL retained after sign-in")
	}
}

func TestTailscaleStatusBoundedAndActiveFirst(t *testing.T) {
	status := &ipnstate.Status{BackendState: "Running", Peer: make(map[key.NodePublic]*ipnstate.PeerStatus)}
	for i := 0; i < peerLimit+10; i++ {
		var id key.NodePublic
		if err := id.UnmarshalText([]byte(fmt.Sprintf("nodekey:%064x", i+1))); err != nil {
			t.Fatal(err)
		}
		status.Peer[id] = &ipnstate.PeerStatus{HostName: fmt.Sprintf("peer-%03d", i), Active: i == peerLimit+9}
	}
	backend := &localStatusFixture{status: status}
	cache := tailnetCache{sources: []tailnetSource{{tag: "a", backend: backend}, {tag: "b", backend: backend}, {tag: "c", backend: backend}}}
	networks, _ := cache.snapshot(time.Now())
	if len(networks[0].Peers) != peerLimit || networks[0].TotalPeers != peerLimit+10 || !networks[0].Peers[0].Active ||
		len(networks[0].Peers)+len(networks[1].Peers)+len(networks[2].Peers) != totalPeerLimit {
		t.Fatal("unbounded projection or lost active peer")
	}
}
