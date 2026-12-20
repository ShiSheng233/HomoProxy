package vmbridge

import (
	"slices"
	"testing"
)

func TestPhysicalServiceSelection(t *testing.T) {
	ports := []Interface{
		{Name: "en0", Kind: "wifi", Up: true, Running: true, IPv4: []string{"192.168.1.20/24"}},
		{Name: "en8", Kind: "ethernet", Up: true, Running: true, IPv4: []string{"10.0.0.5/24", "10.0.0.8/24"}},
		{Name: "utun1", Kind: "ethernet", Up: true, Running: true, IPv4: []string{"172.19.0.1/30"}},
	}
	wifi := ipv4Service{name: "en0", addresses: "192.168.1.20", dns: "192.168.1.1", order: 2, fallback: true}
	lan := ipv4Service{name: "en8", addresses: "10.0.0.7,10.0.0.8", dns: "10.0.0.8,10.0.0.1", order: 1, fallback: true}
	vpn := ipv4Service{name: "utun1", addresses: "172.19.0.1", dns: "172.19.0.2", primary: true}
	for _, order := range [][]ipv4Service{{wifi, lan, vpn}, {vpn, lan, wifi}} {
		applyServices(ports, order)
		if ports[0].Primary || !ports[1].Primary || ports[2].Primary ||
			ports[1].PrimaryIPv4 != "10.0.0.8" || ports[2].PrimaryIPv4 != "" ||
			!slices.Equal(ports[1].DNS, []string{"10.0.0.1"}) || !slices.Equal(ports[0].DNS, []string{"192.168.1.1"}) ||
			len(ports[2].DNS) != 0 {
			t.Fatal("wrong primary or DNS unexpectedly crossed services")
		}
	}
	lan.dns = ""
	applyServices(ports, []ipv4Service{wifi, lan})
	if ports[0].Primary || !ports[1].Primary || len(ports[1].DNS) != 0 {
		t.Fatal("empty DNS promoted another network or preserved a stale resolver")
	}
	ports[1].Running = false
	applyServices(ports, []ipv4Service{wifi, lan})
	if !ports[0].Primary || ports[1].Primary || len(ports[1].DNS) != 0 {
		t.Fatal("down adapter won service order")
	}
	ports[1].Running = true
	lan.primary = true
	lan.fallback, wifi.fallback = false, false
	lan.addresses = "10.0.0.10"
	applyServices(ports, []ipv4Service{wifi, lan})
	if ports[0].Primary || ports[1].Primary || len(ports[1].DNS) != 0 {
		t.Fatal("stale service matched a reused interface")
	}
	other := wifi
	other.dns = "198.51.100.2"
	applyServices(ports, []ipv4Service{wifi, other})
	if len(ports[0].DNS) != 0 || ports[0].Primary {
		t.Fatal("arbitrarily chose an ambiguous resolver")
	}
	wifi.primary = true
	applyServices(ports, []ipv4Service{wifi, other})
	if !ports[0].Primary || !slices.Equal(ports[0].DNS, []string{wifi.dns}) {
		t.Fatal("explicit active service did not win")
	}
	applyServices(ports, nil)
	if ports[0].Primary || ports[0].PrimaryIPv4 != "" || len(ports[0].DNS) != 0 || !ports[0].Up || len(ports[0].IPv4) != 1 {
		t.Fatal("failed DNS query changed the bridge inventory or left stale state")
	}
}

func TestServiceIPv4IgnoresAliasOrder(t *testing.T) {
	ports := []Interface{{Name: "en0", Kind: "wifi", Up: true, Running: true, IPv4: []string{
		"10.0.0.2/24", "192.168.1.12/24", "192.168.1.9/24", "192.168.1.8/32", "192.168.1.0/24",
		"192.168.1.255/24", "169.254.0.3/16", "172.19.0.2/30", "bad-prefix",
	}}}
	services := []ipv4Service{{name: "en0", primary: true,
		addresses: "192.168.1.8,192.168.1.0,192.168.1.255,169.254.0.3,192.168.1.9,192.168.1.12"}}
	for range 2 {
		before := slices.Clone(ports[0].IPv4)
		applyServices(ports, services)
		if !ports[0].Primary || ports[0].PrimaryIPv4 != "192.168.1.9" || !slices.Equal(ports[0].IPv4, before) {
			t.Fatal("kernel alias order overrode service order or changed bridge metadata")
		}
		slices.Reverse(ports[0].IPv4)
	}
	services[0].addresses = "172.19.0.2"
	applyServices(ports, services)
	if ports[0].PrimaryIPv4 != "172.19.0.2" {
		t.Fatal("service change did not select the usable /30 address")
	}
	services[0].addresses = "192.168.1.8,192.168.1.255,169.254.0.3"
	applyServices(ports, services)
	if ports[0].Primary || ports[0].PrimaryIPv4 != "" {
		t.Fatal("an unrelated alias stood in for a missing service address")
	}
}
