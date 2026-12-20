package profile

import (
	"encoding/json"
	"errors"
	"io"
	"net/netip"
	"net/url"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/net/idna"
)

var malformed = errors.New("需要有效的 sing-box JSON 配置，不能含有重复字段、过深的嵌套或多份文档")

// Decode only data, not sing-box objects with custom unmarshalling behavior.
// Reject duplicate keys instead of letting different JSON readers disagree.
func parse(raw string) (object, error) {
	if len(raw) > 2<<20 || !utf8.ValidString(raw) {
		return nil, errors.New("订阅必须使用 UTF-8，最大为 2 MB")
	}
	dec := json.NewDecoder(strings.NewReader(raw))
	dec.UseNumber()
	v, err := readValue(dec, 0)
	doc, ok := v.(object)
	if err != nil || !ok {
		return nil, malformed
	}
	if _, err = dec.Token(); err != io.EOF {
		return nil, malformed
	}
	return doc, nil
}

func readValue(d *json.Decoder, depth int) (any, error) {
	if depth > 64 {
		return nil, malformed
	}
	token, err := d.Token()
	if err != nil {
		return nil, malformed
	}
	switch token {
	case json.Delim('{'):
		obj := object{}
		for d.More() {
			k, err := d.Token()
			key, ok := k.(string)
			if err != nil || !ok {
				return nil, malformed
			}
			if _, dup := obj[key]; dup {
				return nil, malformed
			}
			v, err := readValue(d, depth+1)
			if err != nil {
				return nil, err
			}
			obj[key] = v
		}
		if end, err := d.Token(); err != nil || end != json.Delim('}') {
			return nil, malformed
		}
		return obj, nil
	case json.Delim('['):
		a := []any{}
		for d.More() {
			item, err := readValue(d, depth+1)
			if err != nil {
				return nil, err
			}
			a = append(a, item)
		}
		if end, err := d.Token(); err != nil || end != json.Delim(']') {
			return nil, malformed
		}
		return a, nil
	default:
		return token, nil
	}
}

func validateSections(root object, fileRouting bool) error {
	for key, value := range root {
		switch key {
		case "$schema", "outbounds", "endpoints", "route", "dns", "log", "http_clients":
		case "inbounds", "services", "network_namespaces", "certificate_providers":
			if a, ok := value.([]any); !ok || len(a) > 0 {
				return errors.New("配置包含额外入口、监听服务或系统组件，请移除后导入")
			}
		default:
			return errors.New("配置含无法安全导入的顶层设置，请只保留出口、DNS 和分流")
		}
	}
	log, err := section(root, "log")
	if err != nil {
		return err
	}
	for key := range log {
		switch key {
		case "disabled", "timestamp", "level":
		default:
			return errors.New("订阅不能指定日志文件")
		}
	}
	route, err := section(root, "route")
	if err != nil {
		return err
	}
	for k, v := range route {
		switch k {
		case "final", "rules", "rule_set", "default_domain_resolver", "default_http_client":
		case "find_neighbor", "default_fallback_delay", "default_network_type", "default_fallback_network_type":
			if !fileRouting {
				return errors.New("请使用按配置文件路由以启用这些选项")
			}
		case "auto_detect_interface":
			if _, ok := v.(bool); !ok {
				return errors.New("auto_detect_interface 应为布尔值")
			}
		default:
			return errors.New("订阅不能更改出口网卡、系统路由或设备发现设置")
		}
	}
	return checkTree(root, "")
}

// Several exporters write optional dialer fields even when unused. Strip
// only values whose meaning is identical to omission. In particular, do not
// accept a non-empty target, a file path or an enabled binding this way.
func unsetOption(field, key string, value any) bool {
	switch key {
	case "bind_interface", "inet4_bind_address", "inet6_bind_address", "netns", "protect_path",
		"plugin", "plugin_opts", "domain_resolver", "detour", "engine", "override_address":
		return value == nil || value == ""
	case "bind_address_no_port", "tcp_multi_path", "kernel_tx", "kernel_rx":
		return value == nil || value == false
	case "routing_mark", "override_port":
		return value == nil || value == json.Number("0")
	case "network_strategy":
		return value == nil
	case "fallback_network_type":
		items, ok := value.([]any)
		return value == nil || ok && len(items) == 0
	case "tag":
		return field == "servers" && (value == nil || value == "")
	case "default", "url":
		return field == "outbounds" && (value == nil || value == "")
	case "final", "default_domain_resolver":
		return (field == "route" || field == "dns") && (value == nil || value == "")
	case "default_http_client":
		return field == "route" && (value == nil || value == "")
	case "http_client", "download_detour":
		return field == "rule_set" && (value == nil || value == "")
	}
	return false
}

// Privileged and filesystem-backed features are not valid in an imported
// profile, even when nested in a DNS, transport, TLS, or rule-set client.
// JSON names must be canonical; sing-box decoders can match names ignoring case.
func checkTree(v any, field string) error {
	switch value := v.(type) {
	case []any:
		for _, child := range value {
			if err := checkTree(child, field); err != nil {
				return err
			}
		}
	case object:
		for k, child := range value {
			for _, r := range k {
				if !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '_' || r == '$') {
					return errors.New("请使用 sing-box 标准小写字段名")
				}
			}
			if unsetOption(field, k, child) {
				delete(value, k)
				continue
			}
			if k == "headers" || k == "extra_headers" {
				h, ok := child.(object)
				if !ok {
					return errors.New("HTTP 请求头必须是对象")
				}
				for _, header := range h {
					if _, ok := header.(string); ok {
						continue
					}
					values, ok := header.([]any)
					if !ok {
						return errors.New("HTTP 请求头只能包含字符串或字符串数组")
					}
					for _, item := range values {
						if _, ok := item.(string); !ok {
							return errors.New("HTTP 请求头只能包含字符串或字符串数组")
						}
					}
				}
				continue
			}
			// Hosts keys are domain names, not option field names.
			if k == "predefined" && field == "servers" && str(value["type"]) == "hosts" {
				if !inlineHosts(child) {
					return errors.New("请使用内嵌的域名和 IP 地址映射")
				}
				continue
			}
			if field == "endpoints" && (k == "listen_port" && child == json.Number("0") ||
				k == "system_interface" && child == false) {
				continue
			}
			if strings.HasSuffix(k, "_path") || strings.HasSuffix(k, "_file") || strings.HasSuffix(k, "_directory") {
				return errors.New("订阅不得访问本地文件、证书或外部程序")
			}
			switch k {
			case "path":
				// HTTP paths are request data, never host filesystem paths.
				switch str(value["type"]) {
				case "http", "https", "h3", "ws", "httpupgrade":
				default:
					return errors.New("配置不能指定本地路径")
				}
			case "bind_interface", "bind_address_no_port", "inet4_bind_address", "inet6_bind_address",
				"routing_mark", "netns", "protect_path", "listen", "listen_port", "system_interface",
				"interface", "interface_name", "auto_route", "auto_redirect", "set_system_proxy",
				"network_strategy", "fallback_network_type", "route_address", "interface_address",
				"default_interface", "default_mark", "override_address", "override_port", "port_mapping",
				"network_namespace", "realm", "kernel_tx", "kernel_rx", "tcp_multi_path":
				return errors.New("订阅不能更改系统网口、监听地址或连接目标")
			case "process_name", "process_path_regex", "user_id", "wifi_ssid", "wifi_bssid", "source_hostname",
				"process_name_regex", "package_name", "package_name_regex", "clash_mode", "plugin", "plugin_opts",
				"spoof", "spoof_method", "tls_spoof", "tls_spoof_method":
				return errors.New("配置要求额外程序、设备信息或不受支持的权限")
			case "engine":
				if str(child) != "go" && !(field == "tls" && str(child) == "apple") {
					return errors.New("不支持此 HTTP 客户端")
				}
			}
			if err := checkTree(child, k); err != nil {
				return err
			}
		}
	}
	return nil
}

func validTag(s string) bool {
	return s != "" && len(s) <= 512 && strings.TrimSpace(s) == s && strings.IndexFunc(s, unicode.IsControl) < 0
}

func validServer(s string) bool {
	if s == "" || strings.ContainsAny(s, "/\\#@? \t\n\r") {
		return false
	}
	if ip, err := netip.ParseAddr(s); err == nil {
		return ip.IsGlobalUnicast() && !ip.Is4In6() && ip.Zone() == ""
	}
	return validDomain(s)
}

func validDomain(s string) bool {
	s = strings.TrimSuffix(s, ".")
	if s == "" || len(s) > 253 {
		return false
	}
	label, err := idna.Lookup.ToASCII(s)
	if err != nil || len(label) > 253 || strings.Trim(label, "0123456789.") == "" {
		return false
	}
	for part := range strings.SplitSeq(label, ".") {
		if len(part) < 1 || len(part) > 63 {
			return false
		}
	}
	return true
}

// Check URL syntax and explicit local destinations without doing a DNS
// lookup. Runtime network policy is still needed to constrain redirections.
func safeURL(raw string, allowHTTP bool) bool {
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.Hostname() == "" || u.Fragment != "" ||
		(u.Scheme != "https" && !(allowHTTP && u.Scheme == "http")) {
		return false
	}
	host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
	if addr, err := netip.ParseAddr(host); err == nil {
		return addr.Zone() == "" && addr.IsGlobalUnicast() && !addr.IsPrivate() && !addr.Is4In6()
	}
	if !strings.Contains(host, ".") || !validDomain(host) {
		return false
	}
	for _, suffix := range []string{".local", ".localhost", ".lan", ".home.arpa", ".internal"} {
		if strings.HasSuffix(host, suffix) {
			return false
		}
	}
	return true
}
