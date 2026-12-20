package profile

import (
	"errors"
	"fmt"
	"maps"
	"net/netip"
	"slices"

	"dev.shisheng.homoproxy/gateway/api"
)

var errPeerAccess = errors.New("请先在本机确认允许端点入站访问")

func (b *compiler) validateAdvertisement(ep object) error {
	if v, exists := ep["advertise_exit_node"]; exists && v != false {
		if !b.input.AllowEndpointAccess {
			return errPeerAccess
		}
		if v != true || str(ep["exit_node"]) != "" {
			return errors.New("发布出口节点时不能同时使用其他出口节点")
		}
	}
	raw, ok := ep["advertise_routes"]
	if !ok {
		return nil
	}
	routes, ok := raw.([]any)
	if !ok {
		return errors.New("发布网段必须是数组")
	}
	for _, item := range routes {
		if !b.input.AllowEndpointAccess {
			return errPeerAccess
		}
		p, err := netip.ParsePrefix(str(item))
		if err != nil || p != p.Masked() || p.Bits() == 0 || !p.Addr().IsGlobalUnicast() || p.Addr().Is4In6() {
			return errors.New("请指定有效的家庭子网")
		}
		belongs := func(lan netip.Prefix) bool {
			return lan.IsValid() && lan.Bits() > 0 && lan.Bits() <= p.Bits() && lan.Contains(p.Addr())
		}
		if !belongs(b.subnet) && !slices.ContainsFunc(b.input.LANPrefixes, belongs) {
			return errors.New("只能发布所选家庭网口的网段或其子网")
		}
	}
	return nil
}

// Group members can be selected after the initial load. Reject any path
// that can return a peer's connection to its own endpoint, including detours.
func (b *compiler) reachesEndpoint(tag, source string) bool {
	visited := make(map[string]bool)
	var walk func(string) bool
	walk = func(name string) bool {
		if name == source {
			return true
		}
		if name == "" || visited[name] {
			return false
		}
		visited[name] = true
		o := b.outs[name]
		if walk(str(o["detour"])) {
			return true
		}
		for _, ref := range b.refs["out:"+name] {
			if len(ref) > 4 && ref[:4] == "out:" && walk(ref[4:]) {
				return true
			}
		}
		return false
	}
	return walk(tag)
}

func (b *compiler) endpointRoutes(root, route object, book *api.RouteBook) error {
	if b.input.FileRouting && route["find_neighbor"] == true {
		b.usesNeighbors = true
	}
	if len(b.endpointTags) == 0 {
		return nil
	}
	if book != nil && b.input.AllowEndpointAccess {
		book.AllowEndpointAccess = true
		// Plain addresses can never be used for transit. CIDRs additionally
		// exclude whole on-link networks from an exit node's default route.
		for addr := range b.hostIPs {
			book.EndpointProtected = append(book.EndpointProtected, addr.String())
		}
		for _, prefix := range slices.Concat([]netip.Prefix{b.subnet, b.tunnel4, b.tunnel6}, b.input.LANPrefixes, b.fakePools) {
			if prefix.IsValid() {
				book.EndpointProtected = append(book.EndpointProtected, prefix.Masked().String())
			}
		}
		slices.Sort(book.EndpointProtected)
		book.EndpointProtected = slices.Compact(book.EndpointProtected)
	}
	if final := str(route["final"]); final != "" {
		b.defaultOutbound = final
	}
	native, err := objects(route, "rules")
	if err != nil {
		return err
	}
	for _, tag := range b.endpointTags {
		ep := b.outs[tag]
		subnets, _ := ep["advertise_routes"].([]any)
		exit := ep["advertise_exit_node"] == true
		published := exit || len(subnets) > 0
		// With an unmodified file router an earlier, unscoped rule can
		// intercept an explicitly authorized service. Do not let it send
		// that connection back into the same endpoint, even via a group.
		lastGrant := -1
		if b.input.FileRouting && !published {
			for i, rule := range native {
				switch str(rule["action"]) {
				case "", "route", "bypass", "hijack-dns":
					names, _ := stringsOf(rule["inbound"])
					if rule["invert"] != true && slices.Contains(names, tag) {
						lastGrant = i
					}
				}
			}
		}
		terminal := false
		for i, r := range native {
			names, _ := stringsOf(r["inbound"])
			scoped := slices.Contains(names, tag) && r["invert"] != true
			if scoped && !b.input.AllowEndpointAccess {
				return errPeerAccess
			}
			if !scoped && !(b.input.FileRouting && (published || i < lastGrant) && (len(names) == 0 || r["invert"] == true)) {
				continue
			}
			if !terminal && b.reachesEndpoint(str(r["outbound"]), tag) {
				return fmt.Errorf("原生分流规则 %d 可能将流量送回来源端点", i+1)
			}
			if scoped && unconditionalPeerRule(r) {
				terminal = true
			}
		}
		if !terminal && (exit || b.input.FileRouting && published) && b.reachesEndpoint(b.defaultOutbound, tag) {
			return errors.New("默认出口会将入站流量送回来源端点")
		}
		if b.input.FileRouting || !published {
			continue
		}
		if len(subnets) > 0 || b.defaultOutbound == "" {
			b.addPeerDirect(root)
		}
	}
	return nil
}

func unconditionalPeerRule(rule object) bool {
	switch str(rule["action"]) {
	case "", "route", "reject":
	default:
		return false
	}
	for k := range rule {
		if k != "inbound" && k != "type" && k != "invert" && !actionKey(k, false) {
			return false
		}
	}
	return true
}

// Only explicitly advertised subnets use this direct outbound. Never reuse
// a subscription's direct entry, which may itself have a detour.
func (b *compiler) addPeerDirect(root object) {
	if b.peerDirect != "" {
		return
	}
	name := "homoproxy-peer-direct"
	for i := 1; b.outs[name] != nil; i++ {
		name = fmt.Sprintf("homoproxy-peer-direct-%d", i)
	}
	direct := object{"type": "direct", "tag": name}
	list, _ := root["outbounds"].([]any)
	root["outbounds"] = append(list, direct)
	b.peerDirect, b.outs[name] = name, direct
	if b.defaultOutbound == "" {
		b.defaultOutbound = name
	}
}

func (b *compiler) emitEndpointRoutes(rules []object, emit func(object, string, int, string)) error {
	for i, r := range rules {
		names, _ := stringsOf(r["inbound"])
		if len(names) == 0 || r["invert"] == true {
			continue
		}
		peers := slices.DeleteFunc(names, func(name string) bool { return name == "tun-in" })
		if len(peers) == 0 {
			continue
		}
		if len(peers) < len(names) {
			rules[i] = maps.Clone(r)
			rules[i]["inbound"] = "tun-in"
			values := make([]any, len(peers))
			for j, peer := range peers {
				values[j] = peer
			}
			r["inbound"] = values
		} else {
			rules[i] = nil
		}
		emit(r, "profile", i+1, "")
		if err := b.rewriteRule(r, false, false); err != nil {
			return fmt.Errorf("原生分流规则 %d 无效，%w", i+1, err)
		}
	}
	for _, tag := range b.endpointTags {
		ep := b.outs[tag]
		if subnets, _ := ep["advertise_routes"].([]any); len(subnets) > 0 {
			emit(object{"inbound": tag, "ip_cidr": subnets, "action": "route", "outbound": b.peerDirect}, "builtin", 0, "")
		}
		if ep["advertise_exit_node"] == true {
			emit(object{"inbound": tag, "action": "route", "outbound": b.defaultOutbound}, "builtin", 0, "")
		}
	}
	return nil
}
