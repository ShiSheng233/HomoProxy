package engine

import (
	"context"
	stdjson "encoding/json"
	"io"
	"reflect"
	"strings"
	"unicode/utf8"

	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json"
)

// CanSwitchSelector is a conservative hint for reusing the same worker. It
// performs no network access. The worker still validates the complete new
// configuration before selecting an outbound in the running instance.
func CanSwitchSelector(old, next string) bool {
	_, _, ok := selectorChange(old, next)
	return ok
}

// Compare the documents as submitted, not normalized sing-box options.
// Normalization can erase distinctions such as omitted fields vs. false.
func selectorChange(old, next string) (tag, target string, ok bool) {
	if old == next {
		return "", "", false
	}
	before, a, valid := selectorDocument(old)
	if !valid {
		return "", "", false
	}
	after, b, valid := selectorDocument(next)
	if !valid || len(a) != len(b) {
		return "", "", false
	}
	for i, entry := range b {
		if reflect.DeepEqual(a[i], entry) {
			continue
		}
		if tag != "" || entry["type"] != "selector" {
			return "", "", false
		}
		target, ok = entry["default"].(string)
		if !ok || strings.TrimSpace(target) == "" {
			return "", "", false
		}
		tag = entry["tag"].(string)
		delete(a[i], "default")
		delete(entry, "default")
	}
	if tag == "" || !reflect.DeepEqual(before, after) {
		return "", "", false
	}
	// The remaining structure is identical. Use sing-box's schema for all
	// nested fields, including outbound options and routing rules.
	if _, err := json.UnmarshalExtendedContext[option.Options](include.Context(context.Background()), []byte(next)); err != nil {
		return "", "", false
	}
	return tag, target, true
}

type configObject = map[string]any

func selectorDocument(raw string) (configObject, []configObject, bool) {
	if len(raw) > 8<<20 || !utf8.ValidString(raw) {
		return nil, nil, false
	}
	dec := stdjson.NewDecoder(strings.NewReader(raw))
	dec.UseNumber()
	value, valid := distinctValue(dec, 0)
	root, ok := value.(configObject)
	if !ok || !valid {
		return nil, nil, false
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, nil, false
	}
	for key, value := range root {
		switch key {
		case "log", "route", "dns":
			if _, ok := value.(configObject); !ok {
				return nil, nil, false
			}
		case "inbounds", "outbounds", "endpoints", "http_clients":
			if _, ok := value.([]any); !ok {
				return nil, nil, false
			}
		default:
			return nil, nil, false
		}
	}
	list, _ := root["outbounds"].([]any)
	endpoints, _ := root["endpoints"].([]any)
	if len(list) == 0 || len(list)+len(endpoints) > 8192 {
		return nil, nil, false
	}
	entries := make([]configObject, len(list))
	names := make(map[string]bool, len(list)+len(endpoints))
	for _, value := range endpoints {
		item, _ := value.(configObject)
		name, _ := item["tag"].(string)
		if strings.TrimSpace(name) == "" || names[name] || (item["type"] != "tailscale" && item["type"] != "wireguard") {
			return nil, nil, false
		}
		names[name] = true
	}
	for i, value := range list {
		item, _ := value.(configObject)
		name, _ := item["tag"].(string)
		kind, _ := item["type"].(string)
		if strings.TrimSpace(name) == "" || names[name] || kind == "" {
			return nil, nil, false
		}
		names[name], entries[i] = true, item
	}
	for _, item := range entries {
		if item["type"] != "selector" {
			continue
		}
		for key := range item {
			switch key {
			case "type", "tag", "outbounds", "default":
			case "interrupt_exist_connections":
				if _, ok := item[key].(bool); !ok {
					return nil, nil, false
				}
			default:
				return nil, nil, false
			}
		}
		members, _ := item["outbounds"].([]any)
		if len(members) == 0 || len(members) > len(names) {
			return nil, nil, false
		}
		choices := make(map[string]bool, len(members))
		for _, member := range members {
			name, _ := member.(string)
			if !names[name] || name == item["tag"] || choices[name] {
				return nil, nil, false
			}
			choices[name] = true
		}
		if v, present := item["default"]; present {
			name, _ := v.(string)
			if !choices[name] {
				return nil, nil, false
			}
		}
	}
	return root, entries, true
}

// Standard JSON decoding otherwise silently accepts duplicate keys. Never
// infer a live edit from an ambiguous document or numbers rounded to float64.
func distinctValue(dec *stdjson.Decoder, depth int) (any, bool) {
	if depth > 64 {
		return nil, false
	}
	token, err := dec.Token()
	if err != nil {
		return nil, false
	}
	switch token {
	case stdjson.Delim('{'):
		object := make(configObject)
		for dec.More() {
			field, err := dec.Token()
			name, ok := field.(string)
			if err != nil || !ok {
				return nil, false
			}
			if _, duplicate := object[name]; duplicate {
				return nil, false
			}
			child, ok := distinctValue(dec, depth+1)
			if !ok {
				return nil, false
			}
			object[name] = child
		}
		end, err := dec.Token()
		return object, err == nil && end == stdjson.Delim('}')
	case stdjson.Delim('['):
		var list []any
		for dec.More() {
			child, ok := distinctValue(dec, depth+1)
			if !ok {
				return nil, false
			}
			list = append(list, child)
		}
		end, err := dec.Token()
		return list, err == nil && end == stdjson.Delim(']')
	default:
		_, isDelimiter := token.(stdjson.Delim)
		return token, !isDelimiter
	}
}
