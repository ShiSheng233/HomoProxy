//go:build with_naive_outbound && with_gvisor

package engine

import (
	"strings"
	"testing"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/profile"
)

// Verify the linked native constructor only. No core.Start, Cronet engine,
// server lookup, socket, host port inspection or TLS handshake is performed.
func TestNaiveStaticConstruction(t *testing.T) {
	const raw = `{
		"dns":{"servers":[{"type":"udp","server":"192.0.2.53","tag":"resolver"}]},
		"outbounds":[{"type":"naive","tag":"node","server":"proxy.example","server_port":443,
		"username":"fixture","password":"not-a-credential","domain_resolver":"resolver",
		"tls":{"enabled":true,"server_name":"proxy.example"},"quic":false}],
		"route":{"final":"node"}}`
	cfg := &pb.Settings{Port: "en99", Vm: "192.168.1.2", Prefix: 24, Dns: "192.168.1.1"}
	in := profile.Input{Shared: true}
	for _, doc := range []string{raw, strings.Replace(raw, `"quic":false`, `"quic":true`, 1)} {
		config, err := profile.Build(cfg, doc, in)
		if err != nil {
			t.Fatal(err)
		}
		candidate, err := prepare(config, nil)
		if err != nil {
			t.Fatal("NaiveProxy was not statically linked or could not construct the outbound")
		}
		opts := candidate.core.Network().DefaultOptions()
		if candidate.core.Outbound().Default().Type() != "naive" || opts.BindInterface != "en99" || opts.DomainResolver != "resolver" {
			t.Fatal("NaiveProxy did not inherit the selected port and independent DNS")
		}
		if err := candidate.close(); err != nil {
			t.Fatal(err)
		}
	}
	for _, invalid := range []string{
		strings.Replace(raw, "proxy.example", "192.168.1.2", 1),
		strings.Replace(raw, `"domain_resolver":"resolver"`, `"domain_resolver":"missing"`, 1),
		strings.Replace(raw, `"quic":false`, `"bind_interface":"utun3"`, 1),
	} {
		if _, err := profile.Build(cfg, invalid, in); err == nil {
			t.Fatal("NaiveProxy overrode protected routing")
		}
	}
}
