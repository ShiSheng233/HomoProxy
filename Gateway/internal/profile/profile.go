// Package profile compiles an untrusted subscription and local device choices
// into the shared sing-box configuration for the LAN and the Mac. It performs
// no I/O and never passes the caller's original document to the proxy engine.
package profile

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/netip"
	"slices"
	"strings"

	"dev.shisheng.homoproxy/gateway/api"
	"dev.shisheng.homoproxy/gateway/api/control"
)

type Input struct {
	Local bool
	// One user-space stack handles authenticated Mac packets and the VM LAN.
	// Its two reserved local sources have no LAN lease or MAC association.
	Shared bool
	DNS6   netip.Addr
	MTU    int
	// HostAddresses are physical Mac addresses. LANPrefixes contains
	// on-link networks on the selected port. Never include a VPN's routes.
	HostAddresses []netip.Addr
	LANPrefixes   []netip.Prefix
	// Sources is the current address ownership snapshot, keyed by MAC.
	// Historical leases and tentative addresses do not belong in this map.
	Sources map[string][]netip.Addr
	// The gateway can supply an authenticated IP-to-MAC table separately
	// from the route rules. The local packet tunnel has no such table.
	DynamicNeighbors bool
	// Neither capability can be granted by the subscription itself.
	AllowEndpointAccess bool
	FileRouting         bool
}

type object = map[string]any

type compiler struct {
	c               *control.Settings
	input           Input
	subnet          netip.Prefix
	tunnel4         netip.Prefix
	tunnel6         netip.Prefix
	hostIPs         map[netip.Addr]bool
	fakePools       []netip.Prefix
	outs            map[string]object
	endpointTags    []string
	defaultOutbound string
	peerDirect      string
	servers         map[string]object
	sets            map[string]bool
	addresses       map[string][]string
	neighbors       map[string]string
	usesNeighbors   bool
	refs            map[string][]string
	// Bound the expansion of repeated source-MAC matches before marshaling.
	remaining int
}

func Build(c *control.Settings, raw string, input Input) (string, error) {
	return build(c, raw, input, nil)
}

// BuildTraced emits the same JSON as Build and one provenance entry for
// each top-level route rule. Source ordinals are one-based in the user's
// original list. DNS server rules and the final fallback are not route rules.
func BuildTraced(c *control.Settings, raw string, input Input) (string, *api.RouteBook, error) {
	book := new(api.RouteBook)
	config, err := build(c, raw, input, book)
	if err != nil {
		return "", nil, err
	}
	book.Manual = maps.Clone(c.Selections)
	return config, book, nil
}

func build(c *control.Settings, raw string, input Input, book *api.RouteBook) (string, error) {
	if c == nil {
		return "", errors.New("缺少家庭网络设置")
	}
	b := &compiler{c: c, input: input, outs: make(map[string]object), servers: make(map[string]object), sets: make(map[string]bool),
		addresses: make(map[string][]string), refs: make(map[string][]string), remaining: 100000}
	inbound, err := b.inbound()
	if err != nil {
		return "", err
	}
	if input.FileRouting {
		inbound["dns_address"] = b.managedDNSAddresses()
	}
	root, err := parse(raw)
	if err != nil {
		return "", err
	}
	if err = validateSections(root, input.FileRouting); err != nil {
		return "", err
	}
	dns, err := section(root, "dns")
	if err != nil {
		return "", err
	}
	// Direct UDP DNS interception can skip the router's neighbor lookup.
	// Preserve CIDR expansion for those configurations, including nested
	// DNS predicates. The MAC table is exclusively for household traffic.
	b.input.DynamicNeighbors = !input.Local && (input.FileRouting || input.DynamicNeighbors && !hasMACRule(dns["rules"]))
	if err = b.indexSources(); err != nil {
		return "", err
	}
	if err = b.reserveFakePools(dns); err != nil {
		return "", err
	}
	if err = b.outbounds(root); err != nil {
		return "", err
	}
	route, err := section(root, "route")
	if err != nil {
		return "", err
	}
	if err = b.endpointRoutes(root, route, book); err != nil {
		return "", err
	}
	if err = b.ruleSets(route); err != nil {
		return "", err
	}
	if err = b.configureDNS(route, dns); err != nil {
		return "", err
	}
	if err = b.httpClients(root, route); err != nil {
		return "", err
	}
	if err = b.validateDependencies(route); err != nil {
		return "", err
	}
	if err = b.routes(route, book); err != nil {
		return "", err
	}
	if book != nil && (input.Shared || input.Local && c.Vm == "") {
		book.LocalSources = []string{b.tunnel4.Addr().String(), b.tunnel6.Addr().String()}
	}
	if b.usesNeighbors {
		route["find_neighbor"] = true
		if book != nil {
			book.Neighbors = b.neighbors
		}
	}
	// Only these sections enter the worker. In particular, never copy
	// extension APIs, subscriptions' log targets, or service definitions.
	result := object{
		"log": object{"disabled": true},
		"dns": dns, "inbounds": []object{inbound}, "route": route,
	}
	for _, key := range []string{"outbounds", "endpoints", "http_clients"} {
		if list, ok := root[key]; ok {
			result[key] = list
		}
	}
	data, err := json.Marshal(result)
	if err != nil || len(data) > 8<<20 {
		return "", errors.New("生成的配置超过 8 MB 或格式不正确")
	}
	return string(data), nil
}

func (b *compiler) inbound() (object, error) {
	c := b.c
	if !validPort(c.Port) {
		return nil, errors.New("请选择有效的物理网口")
	}
	var vm netip.Addr
	var addr netip.Prefix
	if b.input.Local && !b.input.Shared && c.Vm == "" {
		host, err := netip.ParseAddr(c.Host)
		if err != nil || !host.Is4() || !host.IsGlobalUnicast() || c.Prefix < 8 || c.Prefix > 30 {
			return nil, errors.New("请检查本机的网络地址")
		}
		b.subnet = netip.PrefixFrom(host, int(c.Prefix)).Masked()
	} else {
		var err error
		vm, err = netip.ParseAddr(c.Vm)
		if err != nil || !vm.Is4() || !vm.IsGlobalUnicast() || c.Prefix < 1 || c.Prefix > 29 {
			return nil, errors.New("请检查 VM 的 IPv4 地址和子网前缀")
		}
		addr = netip.PrefixFrom(vm, int(c.Prefix))
		b.subnet = addr.Masked()
		if vm == b.subnet.Addr() || !b.subnet.Contains(vm.Next()) || vm.String() == c.Host || vm.String() == c.Router {
			return nil, errors.New("请为 VM 选择独立的可用地址")
		}
	}
	if err := b.reserveInterfaces(vm); err != nil {
		return nil, err
	}
	mtu := b.input.MTU
	if mtu == 0 {
		mtu = 1500
	}
	// The home IPv6 toggle controls advertisements and LAN admission only.
	// Local traffic must not escape the Mac tunnel on a dual-stack network.
	dualStack := b.input.Local || b.input.Shared || c.Ipv6
	if mtu < 576 || mtu > 65535 || dualStack && mtu < 1280 {
		return nil, errors.New("网口 MTU 不适用")
	}
	v6 := ""
	if b.input.Shared {
		// Keep the VM subnet first for LAN broadcast filtering. The Mac's
		// addresses are independent of the DHCP pool and VM's current MAC.
		return object{"type": "tun", "tag": "tun-in",
			"address": []string{addr.String(), b.tunnel4.String(), b.tunnel6.String()},
			"mtu":     mtu, "stack": "gvisor", "auto_route": false, "dns_mode": "disabled"}, nil
	} else if b.input.Local {
		addr = b.tunnel4
		v6 = b.tunnel6.String()
	} else if c.Ipv6 {
		if !b.input.DNS6.Is6() || !b.input.DNS6.IsPrivate() || b.input.DNS6.Is4In6() || b.input.DNS6.Zone() != "" {
			return nil, errors.New("缺少 VM 的 IPv6 DNS 地址")
		}
		v6 = netip.PrefixFrom(b.input.DNS6, 64).String()
	}
	addresses := []string{addr.String()}
	if dualStack {
		addresses = append(addresses, v6)
	}
	return object{"type": "tun", "tag": "tun-in", "address": addresses, "mtu": mtu, "stack": "gvisor", "auto_route": false, "dns_mode": "disabled"}, nil
}

// LocalLayout exposes only the network addresses and MTU the extension
// installs. Proxy credentials, DNS policy and device settings stay in the daemon.
func LocalLayout(c *control.Settings, input Input) (string, []string, error) {
	if c == nil {
		return "", nil, errors.New("缺少网口设置")
	}
	input.Local, input.Shared = true, false
	b := compiler{c: c, input: input}
	inbound, err := b.inbound()
	if err != nil {
		return "", nil, err
	}
	data, err := json.Marshal(object{"inbounds": []object{{
		"type": "tun", "address": inbound["address"], "mtu": inbound["mtu"],
	}}})
	return string(data), []string{b.tunnel4.Addr().String(), b.tunnel6.Addr().String()}, err
}

func validPort(s string) bool {
	if len(s) < 3 || len(s) > 15 || !strings.HasPrefix(s, "en") {
		return false
	}
	for _, r := range s[2:] {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

func section(doc object, key string) (object, error) {
	v, exists := doc[key]
	if !exists {
		return object{}, nil
	}
	o, ok := v.(object)
	if !ok {
		return nil, fmt.Errorf("%s 必须是 JSON 对象", key)
	}
	return o, nil
}

func objects(doc object, key string) ([]object, error) {
	v, exists := doc[key]
	if !exists {
		return nil, nil
	}
	list, ok := v.([]any)
	if !ok {
		return nil, fmt.Errorf("%s 必须是数组", key)
	}
	result := make([]object, 0, len(list))
	for i, item := range list {
		x, ok := item.(object)
		if !ok {
			return nil, fmt.Errorf("%s 的第 %d 项格式不正确", key, i+1)
		}
		result = append(result, x)
	}
	return result, nil
}

func stringsOf(v any) ([]string, error) {
	if s, ok := v.(string); ok && s != "" {
		return []string{s}, nil
	}
	a, ok := v.([]any)
	if !ok || len(a) == 0 {
		return nil, errors.New("需要非空字符串或字符串数组")
	}
	ret := make([]string, 0, len(a))
	for _, v := range a {
		s, ok := v.(string)
		if !ok || s == "" {
			return nil, errors.New("列表中的值必须是非空字符串")
		}
		ret = append(ret, s)
	}
	return ret, nil
}

func str(v any) string { s, _ := v.(string); return s }

func (b *compiler) outbounds(root object) error {
	list, err := objects(root, "outbounds")
	if err != nil {
		return err
	}
	endpoints, err := objects(root, "endpoints")
	if err != nil {
		return err
	}
	if len(list)+len(endpoints) > 8192 {
		return errors.New("出口和端点合计不能超过 8192 项")
	}
	if err := b.indexDestinations(list, endpoints); err != nil {
		return err
	}
	if len(list) > 0 {
		b.defaultOutbound = str(list[0]["tag"])
	} else if err := b.implicitDirect(root); err != nil {
		return err
	}
	for i, o := range list {
		name, kind := str(o["tag"]), str(o["type"])
		switch kind {
		case "selector", "urltest":
			members, err := stringsOf(o["outbounds"])
			if _, array := o["outbounds"].([]any); err != nil || !array {
				return fmt.Errorf("策略组 %d 没有候选出口", i+1)
			}
			for _, tag := range members {
				if b.outs[tag] == nil {
					return fmt.Errorf("策略组 %d 引用了缺失的出口", i+1)
				}
				b.refs["out:"+name] = append(b.refs["out:"+name], "out:"+tag)
			}
			if d, ok := o["default"]; ok && !slices.Contains(members, str(d)) {
				return fmt.Errorf("策略组 %d 的默认出口不在候选列表中", i+1)
			}
			if kind == "selector" {
				if chosen, ok := b.c.Selections[name]; ok {
					if !slices.Contains(members, chosen) {
						return fmt.Errorf("策略组 %d 不再包含已选出口", i+1)
					}
					o["default"] = chosen
				}
			} else if target, ok := o["url"]; ok && !safeURL(str(target), true) {
				return errors.New("自动选择组的网址无效或指向本地网络")
			}
		case "direct", "block":
		case "socks", "http", "shadowsocks", "snell", "vmess", "trojan", "naive", "ssh", "shadowtls", "vless", "anytls", "hysteria", "hysteria2", "tuic":
			if !b.validUpstream(str(o["server"])) {
				return fmt.Errorf("出口 %d 的地址无效或与本机、网关或 FakeIP 冲突", i+1)
			}
		default:
			return fmt.Errorf("出口 %d 的类型不支持或需要额外系统权限", i+1)
		}
	}
	for tag := range b.c.Selections {
		if str(b.outs[tag]["type"]) != "selector" {
			return errors.New("已保存的手动策略组不存在或类型已变更")
		}
	}
	return nil
}

func (b *compiler) ruleSets(route object) error {
	list, err := objects(route, "rule_set")
	if err != nil {
		return err
	}
	for i, rs := range list {
		tags, err := stringsOf(rs["tag"])
		if err != nil {
			return fmt.Errorf("规则集 %d 缺少名称", i+1)
		}
		for _, tag := range tags {
			if !validTag(tag) || b.sets[tag] {
				return fmt.Errorf("规则集 %d 名称无效或重复", i+1)
			}
			b.sets[tag] = true
		}
		switch str(rs["type"]) {
		case "remote":
			if !b.validDownloadURL(str(rs["url"])) {
				return fmt.Errorf("规则集 %d 必须使用远程 HTTPS 地址", i+1)
			}
			if d, ok := rs["download_detour"]; ok && b.outs[str(d)] == nil {
				return errors.New("规则集下载出口不存在")
			}
		case "inline", "":
			if _, err := objects(rs, "rules"); err != nil {
				return err
			}
		default:
			return errors.New("请使用内嵌规则集或 HTTPS 远程规则集")
		}
	}
	return nil
}

func (b *compiler) routes(route object, book *api.RouteBook) error {
	if target, ok := route["final"]; ok && b.outs[str(target)] == nil {
		return errors.New("默认出口已经不存在")
	}
	route["default_interface"] = b.c.Port
	route["auto_detect_interface"] = false
	native, err := objects(route, "rules")
	if err != nil {
		return err
	}
	// Keep source metadata and the actual JSON rule in one insertion
	// operation. Duplicate conditions and skipped devices cannot shift
	// another rule's source number.
	capacity := 2 + len(native) + len(b.c.Rules) + len(b.c.Devices)
	rules := make([]object, 0, capacity)
	if book != nil {
		book.Rules = make([]*api.RuleSource, 0, capacity)
	}
	emit := func(r object, kind string, number int, mac string) {
		rules = append(rules, r)
		if book == nil {
			return
		}
		source := &api.RuleSource{Kind: kind, Number: int32(number), Mac: mac}
		switch kind {
		case "builtin":
			source.Match = str(r["action"])
		case "exception":
			exception := b.c.Rules[number-1]
			source.Match = exception.Kind
			source.Value = exceptionValue(exception.Value)
		case "profile":
			source.Match, source.Value = describeRule(r)
		}
		book.Rules = append(book.Rules, source)
	}
	if !b.input.FileRouting && len(b.endpointTags) != 0 {
		if err := b.emitEndpointRoutes(native, emit); err != nil {
			return err
		}
		emit(object{"inbound": b.endpointTags, "action": "reject"}, "builtin", 0, "")
	}
	if b.input.FileRouting {
		// No generated route, reordered rule or local override. The endpoint
		// adapter enforces peer access before invoking this native router.
		for i, r := range native {
			emit(r, "profile", i+1, "")
			if err := b.rewriteRule(r, false, false); err != nil {
				return fmt.Errorf("原生分流规则 %d 无效，%w", i+1, err)
			}
		}
		if _, exists := route["rules"]; exists {
			route["rules"] = rules
		}
		return nil
	}
	// Do not send the gateway's DNS service to an ordinary proxy node.
	// Sniff before any domain-based policies.
	emit(object{"port": 53, "action": "hijack-dns"}, "builtin", 0, "")
	emit(object{"action": "sniff"}, "builtin", 0, "")
	type pending struct {
		number int
		rule   object
	}
	var globals []pending
	for i, rule := range b.c.Rules {
		val, err := b.exception(rule)
		if err != nil {
			return fmt.Errorf("例外规则 %d 无效，%w", i+1, err)
		}
		if val == nil {
			continue
		}
		if rule.Mac == "" {
			globals = append(globals, pending{i + 1, val})
		} else {
			emit(val, "exception", i+1, rule.Mac)
		}
	}
	// Stable iteration avoids restarting the core on an unchanged policy.
	for _, mac := range slices.Sorted(maps.Keys(b.c.Devices)) {
		d := b.c.Devices[mac]
		if d == nil {
			return errors.New("设备配置为空")
		}
		if d.Outbound == "" {
			continue
		}
		if b.outs[d.Outbound] == nil {
			return errors.New("设备设置引用的出口已不存在")
		}
		if !b.input.Local && d.Managed && b.input.DynamicNeighbors {
			b.usesNeighbors = true
			emit(object{"source_mac_address": []string{mac}, "action": "route", "outbound": d.Outbound}, "device", 0, mac)
		} else if !b.input.Local && d.Managed && len(b.addresses[mac]) != 0 {
			emit(object{"source_ip_cidr": b.addresses[mac], "action": "route", "outbound": d.Outbound}, "device", 0, mac)
		}
	}
	for _, item := range globals {
		emit(item.rule, "exception", item.number, "")
	}
	for i, r := range native {
		if r == nil {
			continue // already emitted with the peer-specific rules
		}
		// Capture the original predicate before rewriteRule expands a MAC
		// into ephemeral addresses or builds a logical conjunction in place.
		emit(r, "profile", i+1, "")
		if err = b.rewriteRule(r, false, false); err != nil {
			return fmt.Errorf("原生分流规则 %d 无效，%w", i+1, err)
		}
	}
	route["rules"] = rules
	return nil
}
