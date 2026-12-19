package profile

import (
	"encoding/json"
	"net/netip"
	"strconv"
	"strings"
	"unicode/utf8"
)

// Exceptions are validated structured UI fields, not arbitrary strings
// extracted from the subscription. Keep a whole valid value or none at all.
func exceptionValue(raw string) string {
	value := strings.TrimSpace(raw)
	if len(value) > 256 || !utf8.ValidString(value) || strings.ContainsAny(value, "\r\n\x00") {
		return ""
	}
	return value
}

// describeRule deliberately avoids echoing native rule JSON. Only single,
// unambiguous predicates have a printable value. For sets, a set's identifier
// does not establish which entry matched; never show a URL or a guessed member.
func describeRule(r object) (string, string) {
	if str(r["type"]) == "logical" {
		return "logical", ""
	}
	var condition string
	var value any
	for k, v := range r {
		if k == "type" || k == "invert" && v == false || actionKey(k, false) {
			continue
		}
		if condition != "" {
			return "complex", ""
		}
		condition, value = k, v
	}
	if list, ok := value.([]any); ok {
		value = nil
		if len(list) == 1 {
			value = list[0]
		}
	}
	s := str(value)
	if len(s) > 96 {
		s = ""
	}
	switch condition {
	case "domain", "domain_suffix":
		return condition, displayDomain(s)
	case "ip_cidr":
		if p, err := netip.ParsePrefix(s); err == nil && !p.Addr().Is4In6() {
			return condition, p.Masked().String()
		}
		if ip, err := netip.ParseAddr(s); err == nil && ip.Zone() == "" && !ip.Is4In6() {
			return condition, ip.String()
		}
	case "protocol":
		switch s {
		case "tls", "http", "quic", "dns", "stun", "bittorrent", "dtls", "ssh", "rdp", "ntp":
			return condition, s
		}
	case "network":
		switch s {
		case "tcp", "udp", "icmp":
			return condition, s
		}
	case "port", "ip_version":
		if n, ok := value.(json.Number); ok && len(n) <= 5 {
			if p, err := strconv.ParseUint(n.String(), 10, 16); err == nil &&
				(condition == "port" && p != 0 || condition == "ip_version" && (p == 4 || p == 6)) {
				return condition, n.String()
			}
		}
	case "rule_set", "source_mac_address", "source_ip_cidr", "ip_is_private", "source_ip_is_private":
		// Private client identifiers and arbitrary set names stay out of traces.
	default:
		return "complex", ""
	}
	return condition, ""
}

func displayDomain(s string) string {
	// Do not reflect URLs, credentials, path fragments, arbitrary dashboard
	// labels, or long opaque subdomains in the connection history.
	host := strings.TrimSuffix(strings.TrimPrefix(s, "."), ".")
	if !strings.Contains(host, ".") || !validDomain(host) {
		return ""
	}
	for part := range strings.SplitSeq(host, ".") {
		if len(part) > 32 {
			return ""
		}
		for i := 0; i < len(part); i++ {
			c := part[i]
			if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-') {
				return ""
			}
		}
	}
	return s
}
