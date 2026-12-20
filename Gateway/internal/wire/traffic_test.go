package wire

import (
	"os"
	"path/filepath"
	"testing"

	"dev.shisheng.homoproxy/gateway/api"
	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/engine"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/dns/transport/hosts"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	boxrule "github.com/sagernet/sing-box/route/rule"
	boxjson "github.com/sagernet/sing/common/json"
	"google.golang.org/protobuf/proto"
)

func wireFixture() *api.Traffic {
	return Traffic(engine.Snapshot{Running: true, UploadBytes: 8000000001, DNSFailures: 8, ProxyFailures: 4,
		Connections: []engine.Connection{{Network: "udp", Active: true, ID: 123}},
		Groups:      []engine.Group{{Tag: "app", Selected: "direct", Candidates: []string{"direct"}}}})
}
func TestSnapshotMapping(t *testing.T) {
	v := wireFixture()
	if !v.Running || v.UploadBytes != 8000000001 || v.ProxyFailures != 4 || v.DnsFailures != 8 ||
		len(v.Connections) != 1 || !v.Connections[0].Active || v.Groups[0].Selected != "direct" {
		t.Fatal("status mapping")
	}
}
func TestSwiftControlContract(t *testing.T) {
	dir := os.Getenv("HOMOPROXY_OFFLINE_FIXTURES")
	if dir == "" {
		t.Skip("run make test-contract to use the Swift producer")
	}
	get := func(name string, msg proto.Message) {
		data, e := os.ReadFile(filepath.Join(dir, name))
		if e != nil {
			t.Fatal(e)
		}
		if e = proto.Unmarshal(data, msg); e != nil {
			t.Fatal(e)
		}
	}
	put := func(name string, msg proto.Message) {
		data, e := proto.Marshal(msg)
		if e != nil {
			t.Fatal(e)
		}
		if e = os.WriteFile(filepath.Join(dir, name), data, 0600); e != nil {
			t.Fatal(e)
		}
	}
	var change pb.Change
	var cmd api.TunnelCommand
	get("change.pb", &change)
	get("command.pb", &cmd)
	conf := change.GetConfig()
	if change.Revision != 501 || !change.FileRouting || !change.AllowEndpointAccess || change.LocalOnly ||
		conf.GetDevices()["00:11:22:33:44:55"].GetAlias() != "客厅电视" ||
		len(conf.GetRules()) != 1 || conf.GetRules()[0].Mac != "local" || cmd.Action != "reload" ||
		len(cmd.LanIpv6) != 2 || cmd.LanIpv6[0] != "2001:db8:87::/64" || cmd.LanIpv6[1] != "fd00:abcd::53/128" {
		t.Fatal("request mismatch")
	}
	compiled, book, err := profile.BuildTraced(conf, change.SingBox, profile.Input{Shared: true})
	if err != nil || len(book.GetRules()) != 3 || book.Rules[2].GetMac() != "local" || len(book.GetLocalSources()) != 2 {
		t.Fatalf("unexpected source map %v", err)
	}
	checkSwiftHosts(t, compiled)
	traffic := wireFixture()
	traffic.Connections[0].Trace = &api.RouteTrace{Rule: book.Rules[2], Index: 3, FinalType: "direct", Hops: []*api.RouteHop{
		{Tag: "家庭", Type: "selector", Reason: "manual", Selected: "影音"},
		{Tag: "影音", Type: "urltest", Reason: "urltest", Selected: "direct"},
	}}
	traffic.Connections[0].Outbound = "direct"
	local := &api.Traffic{Running: true, Tailscale: []*api.TailscaleNetwork{{
		Tag: "家庭网络", HomeDerp: "hkg", Report: &api.TailscaleReport{CheckedAt: 1_800_000_000,
			MappingVaries: proto.Bool(false), Regions: []*api.DerpRegion{{Id: 2, Code: "hkg", LatencyUs: 14300}}},
		Peers: []*api.TailscalePeer{{Name: "phone", Active: true, Online: true, Path: "derp", Derp: "nrt"}},
	}}}
	put("status.pb", &pb.Status{Ready: true, Running: true, Revision: 502, Config: conf, DhcpReady: true, DroppedPackets: 41,
		LocalAttached: true, LocalTraffic: local, FileRouting: change.FileRouting,
		LinkEpoch: "ethernet-epoch", DesiredRunning: true, Traffic: traffic, Devices: []*pb.Device{{Ipv6: []string{"fd00::1234"}}}})
	put("local.pb", &pb.LocalSettings{LanIpv6: cmd.LanIpv6, Ticket: make([]byte, 32)})
	put("reply.pb", &api.TunnelReply{Ok: true})
}

func checkSwiftHosts(t *testing.T, compiled string) {
	t.Helper()
	ctx := include.Context(t.Context())
	opt, err := boxjson.UnmarshalExtendedContext[option.Options](ctx, []byte(compiled))
	if err != nil || opt.DNS == nil || opt.DNS.Final != "upstream" || len(opt.DNS.Rules) != 1 {
		t.Fatalf("invalid DNS defaults or routing in Swift profile: %v", err)
	}
	rule, err := boxrule.NewDNSRule(ctx, nil, opt.DNS.Rules[0], true, false)
	if err != nil {
		t.Fatal(err)
	}
	action, ok := rule.Action().(*boxrule.RuleActionDNSRoute)
	if !ok || action.Server != "hosts" {
		t.Fatal("mapped names must route to the Hosts server")
	}
	for domain, want := range map[string]bool{
		"Printer.home.arpa": true, "nas.home.arpa": true,
		"other.home.arpa": false, "sub.printer.home.arpa": false,
	} {
		if rule.Match(&adapter.InboundContext{Domain: domain}) != want {
			t.Errorf("unexpected Hosts routing for %s", domain)
		}
	}
	for _, server := range opt.DNS.Servers {
		if server.Tag != action.Server {
			continue
		}
		options, ok := server.Options.(*option.HostsDNSServerOptions)
		if !ok || len(options.Path) != 1 || options.Path[0] != "/dev/null" {
			t.Fatal("expected isolated inline Hosts transport")
		}
		transport, err := hosts.NewTransport(ctx, nil, server.Tag, *options)
		if err != nil {
			t.Fatal(err)
		}
		answer, err := transport.Exchange(ctx, new(dns.Msg).SetQuestion("printer.home.arpa.", dns.TypeA))
		if err != nil || len(answer.Answer) != 1 {
			t.Fatalf("missing Hosts answer: %v", err)
		}
		if record, ok := answer.Answer[0].(*dns.A); !ok || record.A.String() != "192.168.87.22" {
			t.Fatal("wrong address for Swift Hosts mapping")
		}
		return
	}
	t.Fatal("missing Hosts transport")
}
