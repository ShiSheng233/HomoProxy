package profile

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strconv"
)

func (b *compiler) validDownloadURL(raw string) bool {
	if !safeURL(raw, false) {
		return false
	}
	u, err := url.Parse(raw)
	if err != nil || !b.validUpstream(u.Hostname()) {
		return false
	}
	if port := u.Port(); port != "" {
		n, err := strconv.ParseUint(port, 10, 16)
		return err == nil && n != 0
	}
	return true
}

// Keep the native client order: when route.default_http_client is absent,
// sing-box chooses the first top-level client. Client names do not share
// the outbound or DNS tag namespace.
func (b *compiler) httpClients(root, route object) error {
	clients, err := objects(root, "http_clients")
	if err != nil {
		return err
	}
	known := make(map[string]bool, len(clients))
	for i, client := range clients {
		tag := str(client["tag"])
		if !validTag(tag) || known[tag] {
			return fmt.Errorf("HTTP 客户端 %d 缺少有效名称或名称重复", i+1)
		}
		known[tag] = true
		if err := b.checkHTTPClient(client); err != nil {
			return fmt.Errorf("HTTP 客户端 %d 无效，%w", i+1, err)
		}
	}
	if tag, ok := route["default_http_client"]; ok && !known[str(tag)] {
		return errors.New("默认 HTTP 客户端不存在")
	}
	sets, err := objects(route, "rule_set")
	if err != nil {
		return err
	}
	for i, set := range sets {
		client, present := set["http_client"]
		if !present {
			continue
		}
		if str(set["type"]) != "remote" || set["download_detour"] != nil {
			return fmt.Errorf("规则集 %d 只能单独使用远程 HTTP 客户端或下载出口", i+1)
		}
		switch v := client.(type) {
		case string:
			if !known[v] {
				return fmt.Errorf("规则集 %d 引用的 HTTP 客户端不存在", i+1)
			}
		case object:
			if _, hasTag := v["tag"]; hasTag {
				// The native inline decoder discards tag. Require a plain
				// string reference rather than silently bypassing its policy.
				return fmt.Errorf("规则集 %d 请用名称引用 HTTP 客户端，内联设置不能带 tag", i+1)
			}
			if err := b.checkHTTPClient(v); err != nil {
				return fmt.Errorf("规则集 %d 的 HTTP 客户端无效，%w", i+1, err)
			}
		default:
			return fmt.Errorf("规则集 %d 的 HTTP 客户端需要名称或内联设置", i+1)
		}
	}
	return nil
}

func (b *compiler) checkHTTPClient(client object) error {
	// The Apple HTTP engine starts an extra local SOCKS listener. Apple's
	// TLS implementation can still be used with Go's bound HTTP transport.
	if engine, ok := client["engine"]; ok && engine != "go" {
		return errors.New("请选择使用绑定网口的 Go HTTP 客户端")
	}
	if detour, ok := client["detour"]; ok && b.outs[str(detour)] == nil {
		return errors.New("下载出口不存在")
	}
	if resolver, ok := client["domain_resolver"]; ok {
		if _, err := b.resolverTag(resolver); err != nil {
			return err
		}
	}
	if raw, ok := client["version"]; ok {
		v, numeric := raw.(json.Number)
		version, err := strconv.ParseUint(v.String(), 10, 8)
		if !numeric || err != nil || version > 3 {
			return errors.New("HTTP 版本无效")
		}
		if tls, ok := client["tls"].(object); ok && version == 3 {
			utls, _ := tls["utls"].(object)
			reality, _ := tls["reality"].(object)
			if tls["engine"] == "apple" || utls["enabled"] == true || reality["enabled"] == true {
				return errors.New("HTTP/3 需要标准 Go TLS")
			}
		}
	}
	return nil
}
