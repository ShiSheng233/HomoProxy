package profile

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"unicode"
)

// With neither a normal outbound nor an explicit final, sing-box creates
// its own direct outbound. Keep that name available for policy references.
func (b *compiler) implicitDirect(root object) error {
	route, err := section(root, "route")
	if err != nil {
		return err
	}
	final := str(route["final"])
	if final != "" && (final != "direct" || b.outs["direct"] != nil) {
		return nil
	}
	if b.outs["direct"] != nil {
		return errors.New("请为名为 direct 的端点指定默认出口，避免与内置直连重名")
	}
	direct := object{"type": "direct", "tag": "direct"}
	b.outs["direct"] = direct
	b.defaultOutbound, b.peerDirect = "direct", "direct"
	if final == "direct" {
		// An explicit final is resolved before the implicit fallback exists.
		root["outbounds"] = []any{direct}
	}
	return nil
}

// sing-box numbers anonymous entries separately in each array, then
// resolves both types of destination in the same namespace.
func (b *compiler) indexDestinations(outbounds, endpoints []object) error {
	for kind, list := range [][]object{outbounds, endpoints} {
		for i, item := range list {
			name, ok := item["tag"].(string)
			if !ok && item["tag"] != nil {
				return errors.New("出口和端点的名称必须是字符串")
			}
			if name == "" {
				name = strconv.Itoa(i)
				item["tag"] = name
			}
			if !validTag(name) || b.outs[name] != nil {
				return errors.New("出口和端点的名称无效或重复")
			}
			if kind == 1 {
				if name == "tun-in" {
					return errors.New("端点不能与受管理的入口同名")
				}
				if err := b.validateEndpoint(item); err != nil {
					return fmt.Errorf("端点 %d 无效，%w", i+1, err)
				}
				b.endpointTags = append(b.endpointTags, name)
			}
			b.outs[name] = item
		}
	}
	return nil
}

func (b *compiler) validateEndpoint(item object) error {
	switch str(item["type"]) {
	case "wireguard":
		if v, ok := item["system"]; ok && v != false {
			return errors.New("WireGuard 只支持用户态连接")
		}
		peers, err := objects(item, "peers")
		if err != nil || len(peers) == 0 {
			return errors.New("请为 WireGuard 指定远端节点")
		}
		for _, peer := range peers {
			raw, _ := peer["port"].(json.Number)
			port, err := strconv.ParseUint(raw.String(), 10, 16)
			if err != nil || port == 0 || !b.validUpstream(str(peer["address"])) {
				return errors.New("WireGuard 需要有效的远端地址和端口")
			}
		}
	case "tailscale":
		for _, field := range []string{"system_interface_name", "system_interface_mtu", "relay_server_port"} {
			if _, ok := item[field]; ok {
				return errors.New("不支持系统网口或中继服务")
			}
		}
		if raw, ok := item["relay_server_static_endpoints"]; ok {
			if list, ok := raw.([]any); !ok || len(list) != 0 {
				return errors.New("不支持中继服务")
			}
		}
		if err := b.validateAdvertisement(item); err != nil {
			return err
		}
		if v, ok := item["ssh_server"]; ok && v != false {
			if ssh, ok := v.(object); !ok || ssh["enabled"] != false {
				return errors.New("不支持 SSH 服务")
			}
		}
		if raw, ok := item["control_url"]; ok && raw != "" {
			u, err := url.Parse(str(raw))
			if err != nil || u.Scheme != "https" || !b.validUpstream(u.Hostname()) || u.User != nil || u.Fragment != "" {
				return errors.New("请使用有效的 HTTPS 控制服务器地址")
			}
		}
	default:
		return errors.New("只支持 WireGuard 和 Tailscale 端点")
	}
	return nil
}

// Tailscale resolves its control and relay hosts. WireGuard resolves domain
// peers at startup. Both need a working DNS path even when using a detour.
func needsResolver(o object) bool {
	switch str(o["type"]) {
	case "tailscale":
		// Tailscale's own DNS transport has an endpoint instead.
		return o["endpoint"] == nil
	case "wireguard":
		peers, _ := objects(o, "peers")
		for _, peer := range peers {
			if _, err := netip.ParseAddr(str(peer["address"])); err != nil {
				return true
			}
		}
	default:
		if target := str(o["server"]); target != "" && o["detour"] == nil {
			_, err := netip.ParseAddr(target)
			return err != nil
		}
	}
	return false
}

func inlineHosts(raw any) bool {
	table, ok := raw.(object)
	if !ok || len(table) == 0 {
		return false
	}
	for name, v := range table {
		addresses, err := stringsOf(v)
		if err != nil || name == "" || strings.IndexFunc(name, unicode.IsControl) >= 0 {
			return false
		}
		for _, value := range addresses {
			if addr, err := netip.ParseAddr(value); err != nil || addr.Zone() != "" {
				return false
			}
		}
	}
	return true
}
