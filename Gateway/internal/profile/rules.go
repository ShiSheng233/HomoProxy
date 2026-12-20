package profile

import (
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strings"

	"dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/lan"
	"golang.org/x/net/idna"
)

func hasMACRule(raw any) bool {
	rules, _ := raw.([]any)
	for _, v := range rules {
		r, _ := v.(object)
		if _, ok := r["source_mac_address"]; ok || hasMACRule(r["rules"]) {
			return true
		}
	}
	return false
}

func (b *compiler) indexSources() error {
	for mac, p := range b.c.Devices {
		m, err := lan.ParseMAC(mac)
		if err != nil || m.String() != mac || p == nil {
			return errors.New("设备 MAC 地址无效，请重新选择设备")
		}
	}
	if b.input.Local {
		return nil
	}
	if b.input.DynamicNeighbors {
		b.neighbors = make(map[string]string)
	}
	owners := make(map[netip.Addr]string)
	for key, addresses := range b.input.Sources {
		m, err := lan.ParseMAC(key)
		if err != nil || m.String() != key {
			return errors.New("当前设备地址不正确")
		}
		managed := b.c.Devices[key].GetManaged()
		for _, addr := range addresses {
			// Link-local addresses belong to neighbor discovery. They cannot
			// appear as proxy traffic, and neither can the Mac or VM itself.
			if !addr.IsGlobalUnicast() || addr.Is4In6() || addr.Zone() != "" || b.hostIPs[addr] ||
				b.tunnel4.Contains(addr) || b.tunnel6.Contains(addr) || !b.c.Ipv6 && addr.Is6() {
				continue
			}
			if addr.Is4() && (!b.subnet.Contains(addr) || addr == b.subnet.Addr() || !b.subnet.Contains(addr.Next()) ||
				addr.String() == b.c.Vm || addr.String() == b.c.Host || addr.String() == b.c.Router) {
				continue
			}
			if owner, ok := owners[addr]; ok {
				if owner != key {
					return errors.New("同一个地址同时属于多台设备，暂停更新分流规则")
				}
				continue
			}
			owners[addr] = key
			if managed {
				if b.input.DynamicNeighbors {
					b.neighbors[addr.String()] = key
				}
				if !b.input.DynamicNeighbors || b.input.FileRouting {
					b.addresses[key] = append(b.addresses[key], netip.PrefixFrom(addr, addr.BitLen()).String())
				}
			}
		}
		slices.Sort(b.addresses[key])
	}
	return nil
}

func (b *compiler) exception(rule *control.Rule) (object, error) {
	if rule == nil || b.outs[rule.GetOutbound()] == nil {
		return nil, errors.New("目标出口不存在")
	}
	r := object{"outbound": rule.Outbound, "action": "route"}
	value := strings.TrimSpace(rule.Value)
	switch rule.Kind {
	case "domain", "domain_suffix":
		prefix := ""
		if rule.Kind == "domain_suffix" && strings.HasPrefix(value, ".") {
			prefix = "."
			value = strings.TrimPrefix(value, ".")
		}
		if !validDomain(value) {
			return nil, errors.New("域名格式错误")
		}
		host, err := idna.Lookup.ToASCII(strings.TrimSuffix(value, "."))
		if err != nil {
			return nil, errors.New("域名格式错误")
		}
		r[rule.Kind] = []string{prefix + strings.ToLower(host)}
	case "ip_cidr":
		p, err := netip.ParsePrefix(value)
		if err != nil || p.Addr().Is4In6() {
			return nil, errors.New("请填写 IPv4 或 IPv6 网段")
		}
		r[rule.Kind] = []string{p.Masked().String()}
	default:
		return nil, errors.New("只支持域名、域名后缀或 IP 网段")
	}
	switch rule.Mac {
	case "": // Global, on both the Mac and the home gateway.
	case "local":
		if b.input.Shared {
			r["source_ip_cidr"] = []string{b.tunnel4.Addr().String() + "/32", b.tunnel6.Addr().String() + "/128"}
		} else if !b.input.Local {
			return nil, nil
		}
	default:
		m, err := lan.ParseMAC(rule.Mac)
		if err != nil || m.String() != rule.Mac {
			return nil, errors.New("设备地址无效")
		}
		if b.input.DynamicNeighbors {
			if !b.c.Devices[rule.Mac].GetManaged() {
				return nil, nil
			}
			b.usesNeighbors = true
			r["source_mac_address"] = []string{rule.Mac}
			break
		}
		sources := b.addresses[rule.Mac]
		if b.input.Local || len(sources) == 0 {
			return nil, nil
		}
		if err = b.charge(len(sources)); err != nil {
			return nil, err
		}
		r["source_ip_cidr"] = sources
	}
	return r, nil
}

func (b *compiler) charge(n int) error {
	b.remaining -= n
	if b.remaining < 0 {
		return errors.New("设备规则展开后超过容量限制")
	}
	return nil
}

func (b *compiler) rewriteRule(r object, dns, nested bool) error {
	if ref, ok := r["rule_set"]; ok {
		names, err := stringsOf(ref)
		if err != nil {
			return err
		}
		for _, tag := range names {
			if !b.sets[tag] {
				return errors.New("缺少指定的规则集")
			}
		}
	}
	if v, ok := r["inbound"]; ok {
		names, err := stringsOf(v)
		if err != nil {
			return errors.New("入口名称无效")
		}
		for _, name := range names {
			if name == "tun-in" {
				continue
			}
			if !b.input.AllowEndpointAccess || !slices.Contains(b.endpointTags, name) {
				return errors.New("入口不存在或尚未允许端点访问")
			}
		}
	}
	if !nested {
		action := str(r["action"])
		switch {
		case dns:
			switch action {
			case "", "route", "evaluate", "respond", "reject", "predefined", "route-options":
			default:
				return errors.New("不支持该 DNS 操作")
			}
			if v, ok := r["server"]; ok && b.servers[str(v)] == nil {
				return errors.New("DNS 服务器不存在")
			}
		case action == "" || action == "route":
			if b.outs[str(r["outbound"])] == nil {
				return errors.New("目标出口不存在")
			}
		case action == "resolve":
			if v, ok := r["server"]; ok && b.servers[str(v)] == nil {
				return errors.New("解析服务器不存在")
			}
		case action == "bypass" && b.input.FileRouting:
			if tag := str(r["outbound"]); tag != "" && b.outs[tag] == nil {
				return errors.New("目标出口不存在")
			}
		case action == "sniff", action == "hijack-dns", action == "reject", action == "route-options":
		default:
			return errors.New("该操作不能用于受管理的网关")
		}
	}
	if str(r["type"]) == "logical" {
		children, err := objects(r, "rules")
		if err != nil || len(children) == 0 || str(r["mode"]) != "and" && str(r["mode"]) != "or" {
			return errors.New("逻辑规则为空或类型不正确")
		}
		for _, child := range children {
			if err = b.rewriteRule(child, dns, true); err != nil {
				return err
			}
		}
		if _, ok := r["source_mac_address"]; ok {
			return errors.New("MAC 条件必须位于逻辑规则的子项中")
		}
		return nil
	}
	matches, ok := r["source_mac_address"]
	if !ok {
		return nil
	}
	names, err := stringsOf(matches)
	if err != nil {
		return err
	}
	if b.input.DynamicNeighbors && !dns {
		for i, name := range names {
			m, err := lan.ParseMAC(name)
			if err != nil {
				return errors.New("MAC 地址无效")
			}
			names[i] = m.String()
		}
		b.usesNeighbors = true
		if b.input.FileRouting {
			return nil
		}
		slices.Sort(names)
		r["source_mac_address"] = slices.Compact(names)
		return nil
	}
	var cidrs []string
	for _, name := range names {
		m, err := lan.ParseMAC(name)
		if err != nil {
			return errors.New("MAC 地址无效")
		}
		sources := b.addresses[m.String()]
		if err = b.charge(len(sources)); err != nil {
			return err
		}
		cidrs = append(cidrs, sources...)
	}
	slices.Sort(cidrs)
	cidrs = slices.Compact(cidrs)
	delete(r, "source_mac_address")
	// sing-box ORs source-IP conditions together. A MAC constraint is
	// independent of those conditions, so preserve the original AND and
	// preserve inversion of the entire match when both are present.
	_, priorCIDR := r["source_ip_cidr"]
	_, private := r["source_ip_is_private"]
	_, set := r["rule_set"]
	if len(cidrs) > 0 && !priorCIDR && !private && !set {
		r["source_ip_cidr"] = cidrs
		return nil
	}
	var clauses []object
	if len(cidrs) == 0 {
		// A rule for an offline device must remain false, including inside
		// OR and inverted expressions. An empty CIDR array matches anything.
		clauses = []object{{"network": "tcp"}, {"network": "udp"}}
	} else {
		clauses = []object{{"source_ip_cidr": cidrs}}
	}
	rest := object{}
	for k, v := range r {
		if k == "type" || k == "invert" || actionKey(k, dns) {
			continue
		}
		rest[k] = v
		delete(r, k)
	}
	if len(rest) > 0 {
		clauses = append(clauses, rest)
	}
	r["type"], r["mode"], r["rules"] = "logical", "and", clauses
	return nil
}

// Action keys remain on the parent when a simple match becomes logical.
// Nested sing-box rules must contain match conditions only.
func actionKey(k string, dns bool) bool {
	switch k {
	case "action", "method", "no_drop", "timeout", "server", "strategy", "disable_cache", "disable_optimistic_cache", "rewrite_ttl", "client_subnet":
		return true
	case "outbound", "fallback_delay", "udp_disable_domain_unmapping", "udp_connect", "udp_timeout", "tls_fragment", "tls_fragment_fallback_delay", "tls_record_fragment", "sniffer":
		return !dns
	case "race", "speculative", "tag", "remove_client_subnet", "rcode", "answer", "ns", "extra":
		return dns
	}
	return false
}

// DNS is an application service at these destinations only. A shared
// worker may not yet have an IPv6 address from a running LAN interface.
func (b *compiler) managedDNSAddresses() []string {
	var result []string
	if b.input.Local || b.input.Shared {
		result = append(result, b.tunnel4.Addr().Next().String(), b.tunnel6.Addr().Next().String())
	}
	if b.c.Vm != "" && (!b.input.Local || b.input.Shared) {
		result = append(result, b.c.Vm)
		v6 := b.input.DNS6
		if b.c.Ipv6 && v6.Is6() && v6.IsPrivate() && !v6.Is4In6() && v6.Zone() == "" {
			result = append(result, v6.String())
		}
	}
	return result
}

func (b *compiler) configureDNS(route, dns object) error {
	list, err := objects(dns, "servers")
	if err != nil {
		return err
	}
	var bootstrap string
	tailDNS := make(map[string]bool)
	for i, s := range list {
		name := str(s["tag"])
		if _, exists := s["tag"]; !exists {
			name = fmt.Sprint(i)
			if !b.input.FileRouting {
				s["tag"] = name
			}
		}
		if !validTag(name) || b.servers[name] != nil {
			return errors.New("DNS 服务器名称无效或重复")
		}
		b.servers[name] = s
		switch str(s["type"]) {
		case "fakeip":
		case "hosts":
			if !inlineHosts(s["predefined"]) {
				return errors.New("Hosts 需要非空的域名和 IP 地址映射")
			}
			// sing-box otherwise automatically reads the system hosts file.
			// Subscription-specified paths have already been rejected.
			s["path"] = "/dev/null"
		case "tailscale":
			endpoint := str(s["endpoint"])
			if str(b.outs[endpoint]["type"]) != "tailscale" || tailDNS[endpoint] {
				return errors.New("Tailscale DNS 需要一个未被其他 DNS 使用的 Tailscale 端点")
			}
			tailDNS[endpoint] = true
			b.refs["dns:"+name] = append(b.refs["dns:"+name], "out:"+endpoint)
		case "udp", "tcp", "tls", "https", "quic", "h3":
			target := str(s["server"])
			if !b.validUpstream(target) {
				return errors.New("DNS 地址无效或与本机、网关或 FakeIP 冲突")
			}
			if _, e := netip.ParseAddr(target); e == nil && bootstrap == "" && s["detour"] == nil {
				bootstrap = name
			}
		default:
			return errors.New("请使用 UDP、TCP、加密 DNS、FakeIP、内嵌 Hosts 或 Tailscale DNS")
		}
	}
	if tag, ok := dns["final"]; ok {
		server := b.servers[str(tag)]
		if server == nil || str(server["type"]) == "fakeip" {
			return errors.New("默认 DNS 服务器不存在或使用了 FakeIP")
		}
	}
	if b.input.FileRouting && len(list) != 0 {
		// The file owns resolver choice, bootstrap policy and reverse mapping.
		// Never silently add an unencrypted fallback to an explicit DNS list.
		return b.rewriteDNSRules(dns)
	}
	if bootstrap == "" {
		// Resolve only endpoint hostnames using the user's independent DNS
		// when the profile itself contains no directly reachable resolver.
		upstream, err := netip.ParseAddr(b.c.Dns)
		standalone := b.input.Local && b.c.Vm == ""
		if err != nil || !standalone && !upstream.Is4() || !b.validUpstream(b.c.Dns) {
			return errors.New("需要可用的独立 DNS 地址以解析服务器域名")
		}
		bootstrap = "homoproxy-upstream"
		for i := 1; b.servers[bootstrap] != nil; i++ {
			bootstrap = fmt.Sprintf("homoproxy-upstream-%d", i)
		}
		up := object{"tag": bootstrap, "type": "udp", "server": b.c.Dns}
		if len(list) == 0 {
			dns["final"] = bootstrap
		}
		b.servers[bootstrap] = up
		list = append(list, up)
	}
	// sing-box 1.14 disallows a FakeIP transport as the default. An
	// explicitly configured real default is preserved regardless of order.
	if _, selected := dns["final"]; !selected && str(list[0]["type"]) == "fakeip" {
		for _, server := range list {
			if str(server["type"]) != "fakeip" {
				dns["final"] = str(server["tag"])
				break
			}
		}
	}
	dns["servers"] = list
	if _, ok := dns["reverse_mapping"]; !ok && !b.input.FileRouting {
		dns["reverse_mapping"] = true
	}
	// A DNS endpoint named by a domain must not resolve its own name
	// recursively. sing-box requires an explicit resolver in this case.
	for _, s := range list {
		if str(s["server"]) == "" || s["domain_resolver"] != nil || s["detour"] != nil {
			continue
		}
		if _, err := netip.ParseAddr(str(s["server"])); err != nil {
			s["domain_resolver"] = bootstrap
		}
	}
	if _, ok := route["default_domain_resolver"]; !ok {
		route["default_domain_resolver"] = bootstrap
	}
	return b.rewriteDNSRules(dns)
}

func (b *compiler) rewriteDNSRules(dns object) error {
	rules, err := objects(dns, "rules")
	if err != nil {
		return err
	}
	for i, r := range rules {
		if err = b.rewriteRule(r, true, false); err != nil {
			return fmt.Errorf("DNS 规则 %d 无效，%w", i+1, err)
		}
	}
	return nil
}

func (b *compiler) resolverTag(v any) (string, error) {
	name := str(v)
	if o, ok := v.(object); ok {
		name = str(o["server"])
	}
	if s := b.servers[name]; s == nil || str(s["type"]) == "fakeip" {
		return "", errors.New("服务器域名解析器不存在，或错误地使用了 FakeIP")
	}
	return "dns:" + name, nil
}

func (b *compiler) validateDependencies(route object) error {
	var fallback string
	var err error
	if v, ok := route["default_domain_resolver"]; ok {
		fallback, err = b.resolverTag(v)
		if err != nil {
			return err
		}
	} else if len(b.servers) == 1 {
		for name := range b.servers {
			fallback = "dns:" + name
		}
	}
	connect := func(from string, o object) error {
		if detour, ok := o["detour"]; ok {
			if b.outs[str(detour)] == nil {
				return errors.New("连接引用的上游出口不存在")
			}
			b.refs[from] = append(b.refs[from], "out:"+str(detour))
		}
		if r, ok := o["domain_resolver"]; ok {
			target, err := b.resolverTag(r)
			if err != nil {
				return err
			}
			b.refs[from] = append(b.refs[from], target)
		} else if fallback != "" && needsResolver(o) {
			b.refs[from] = append(b.refs[from], fallback)
		}
		return nil
	}
	for name, o := range b.outs {
		if err = connect("out:"+name, o); err != nil {
			return err
		}
	}
	for name, s := range b.servers {
		if err = connect("dns:"+name, s); err != nil {
			return err
		}
	}
	// Validate inactive selector choices as well. They may become active
	// without another subscription update.
	visiting, done := map[string]bool{}, map[string]bool{}
	var walk func(string) error
	walk = func(key string) error {
		if visiting[key] {
			return errors.New("出口、策略组或 DNS 之间存在循环引用")
		}
		if done[key] {
			return nil
		}
		visiting[key] = true
		for _, target := range b.refs[key] {
			if err := walk(target); err != nil {
				return err
			}
		}
		visiting[key] = false
		done[key] = true
		return nil
	}
	for key := range b.refs {
		if err := walk(key); err != nil {
			return err
		}
	}
	return nil
}
