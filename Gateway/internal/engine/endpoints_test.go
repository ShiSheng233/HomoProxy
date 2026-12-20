//go:build with_gvisor && with_wireguard && with_tailscale

package engine

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	boxjson "github.com/sagernet/sing/common/json"
)

// These configurations are constructed and inspected only. There is no
// core.Start, no network lookup, login, host interface or state directory.
func endpointProfile(t *testing.T, extra string) string {
	t.Helper()
	raw := `{"endpoints":[
		{"type":"wireguard","tag":"wg","address":["10.22.0.2/32"],
		 "private_key":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=",
		 "peers":[{"address":"192.0.2.11","port":51820,
		  "public_key":"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=","allowed_ips":["0.0.0.0/0"]}]},
		{"type":"tailscale","tag":"mesh","hostname":"offline-test","control_url":"https://control.example"}]` + extra + `}`
	c := &pb.Settings{Port: "en99", Vm: "192.168.1.2", Dns: "192.168.1.1", Prefix: 24}
	config, err := profile.Build(c, raw, profile.Input{Shared: true})
	if err != nil {
		t.Fatal(err)
	}
	return config
}

func TestEndpointCorePreflight(t *testing.T) {
	for _, tc := range []struct{ extra, final string }{
		{"", "direct"},
		{`,"route":{"final":"wg"}`, "wg"},
		{`,"route":{"final":"mesh"}`, "mesh"},
		{`,"outbounds":[{"type":"selector","tag":"group","outbounds":["wg","mesh"],"default":"wg"}]`, "group"},
	} {
		raw := endpointProfile(t, tc.extra)
		candidate, err := prepare(raw, nil)
		if err != nil {
			t.Fatal("sing-box construction failed", err)
		}
		manager := candidate.core.Outbound()
		if manager.Default().Tag() != tc.final || len(candidate.tailnets.sources) != 0 {
			t.Fatal("incorrect native fallback or premature login")
		}
		for name, kind := range map[string]string{"wg": "wireguard", "mesh": "tailscale"} {
			ep, ok := manager.Outbound(name)
			if !ok || ep.Type() != kind {
				t.Fatal("missing endpoint in native outbound lookup")
			}
		}
		if err := candidate.close(); err != nil {
			t.Fatal(err)
		}
	}
}

func TestEndpointWorkerIsolationAndSelector(t *testing.T) {
	before := endpointProfile(t, `,"outbounds":[{"type":"selector","tag":"group","outbounds":["wg","mesh"],"default":"wg"}]`)
	after := strings.Replace(before, `"default":"wg"`, `"default":"mesh"`, 1)
	if !CanSwitchSelector(before, after) ||
		CanSwitchSelector(before, strings.Replace(after, "192.0.2.11", "192.0.2.12", 1)) ||
		CanSwitchSelector(before, strings.Replace(after, "control.example", "other.example", 1)) {
		t.Fatal("selector did not distinguish endpoint changes from a manual edit")
	}
	parse := func() option.Options {
		opts, err := boxjson.UnmarshalExtendedContext[option.Options](include.Context(context.Background()), []byte(before))
		if err != nil {
			t.Fatal(err)
		}
		return opts
	}
	calls := 0
	worker := NewWorker(nil, func(tag, authority string) (string, string, error) {
		calls++
		if tag != "mesh" || authority != "https://control.example" {
			t.Fatal("wrong state namespace")
		}
		return "/synthetic/mesh", "/synthetic/inbox", nil
	})
	p := platform{owner: worker}
	check := parse()
	if err := (&platform{}).prepareEndpoints(&check); err != nil ||
		check.Endpoints[1].Options.(*option.TailscaleEndpointOptions).StateDirectory != "" || calls != 0 {
		t.Fatal("preflight accessed private state")
	}
	if err := (&platform{owner: New(nil)}).prepareEndpoints(&check); err == nil {
		t.Fatal("ordinary engine was able to start Tailscale outside worker isolation")
	}
	ready := parse()
	if err := p.prepareEndpoints(&ready); err != nil {
		t.Fatal(err)
	}
	ts := ready.Endpoints[1].Options.(*option.TailscaleEndpointOptions)
	if ts.StateDirectory != "/synthetic/mesh" || ts.TaildropDirectory != "/synthetic/inbox" || calls != 1 {
		t.Fatal("incorrect private directory injection")
	}
	for _, change := range []func(*option.Options){
		func(o *option.Options) { o.Endpoints[0].Options.(*option.WireGuardEndpointOptions).System = true },
		func(o *option.Options) {
			o.Endpoints[1].Options.(*option.TailscaleEndpointOptions).StateDirectory = "/untrusted"
		},
		func(o *option.Options) {
			o.Endpoints[1].Options.(*option.TailscaleEndpointOptions).SystemInterface = true
		},
	} {
		bad := parse()
		change(&bad)
		if err := p.prepareEndpoints(&bad); err == nil {
			t.Fatal("worker accepted an unsafe endpoint configuration")
		}
	}
	publish := parse()
	publish.Endpoints[1].Options.(*option.TailscaleEndpointOptions).AdvertiseExitNode = true
	if err := p.prepareEndpoints(&publish); err != nil {
		t.Fatal(err)
	}
	if _, err := p.peerGrant(nil); err == nil {
		t.Fatal("publication was allowed without a separate local grant")
	}
}

func TestEndpointLoginOnlyWhilePending(t *testing.T) {
	const raw = "https://login.tailscale.com/a/PrivateExample"
	for _, invalid := range []string{
		"", "https://", "http://test.example/login", "https://secret@test.example",
		"https://test.example\n/unsafe", "file:///private", raw + strings.Repeat("x", 4096),
	} {
		if tailscaleLoginURL("NeedsLogin", invalid) != "" {
			t.Fatal("invalid link reached the application")
		}
	}
	if tailscaleLoginURL("NeedsLogin", raw) != raw || tailscaleLoginURL("NoState", raw) != raw {
		t.Fatal("pending HTTPS login suppressed")
	}
	if b, err := json.Marshal(Snapshot{TailscaleLoginURL: raw}); err != nil || strings.Contains(string(b), raw) {
		t.Fatal("authorization URL leaked to JSON")
	}
	if tailscaleLoginURL("Running", raw) != "" {
		t.Fatal("expired signup link retained")
	}
}
