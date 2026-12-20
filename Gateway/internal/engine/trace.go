package engine

import (
	"errors"
	"maps"
	"net"
	"reflect"
	"strings"
	"sync"
	"unicode"
	"unicode/utf8"

	"dev.shisheng.homoproxy/gateway/api"
	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
)

// Rule identities are scoped to a single core. Counters and bounded history
// survive a reload, but the next core never reuses the old pointer table.
type routeTracker struct {
	traffic *accounting
	index   map[adapter.Rule]int32
	count   int
	mu      sync.RWMutex
	book    *api.RouteBook
}

func newRouteTracker(traffic *accounting, rules []adapter.Rule) *routeTracker {
	t := &routeTracker{traffic: traffic, index: make(map[adapter.Rule]int32, len(rules)), count: len(rules)}
	for i, rule := range rules {
		if isRulePointer(rule) {
			t.index[rule] = int32(i + 1)
		}
	}
	return t
}

func isRulePointer(rule adapter.Rule) bool {
	v := reflect.ValueOf(rule)
	return v.Kind() == reflect.Pointer && !v.IsNil()
}

func (s *instance) setBook(book *api.RouteBook, previous *instance) error {
	grant, err := s.platform.peerGrant(book)
	if err != nil {
		return err
	}
	table, err := s.platform.neighbors.validate(book)
	if err != nil {
		return err
	}
	// An entirely new router may no longer need MAC lookup (for example
	// when resuming the original file rules). Its old reader is retired
	// before Start. An in-place edit may only add to the live device map.
	if previous != nil && (table != nil || previous == s) && !table.extends(previous.platform.neighbors.current.Load()) {
		return errors.New("removing or reassigning a device address requires a new worker")
	}
	t := s.routes
	var frozen *api.RouteBook
	if book != nil {
		if len(book.Rules) != t.count {
			return errors.New("route metadata does not match compiled rules")
		}
		frozen = &api.RouteBook{Rules: make([]*api.RuleSource, t.count), Manual: maps.Clone(book.Manual)}
		for i, source := range book.Rules {
			frozen.Rules[i] = sourceSummary(source)
		}
	}
	t.mu.Lock()
	t.book = frozen
	s.platform.peers.Store(grant)
	s.platform.neighbors.publish(table)
	t.mu.Unlock()
	return nil
}

// Republish only the compiler's summary fields. In particular, never call
// Rule.String, retain the rule object in history, or copy unknown proto fields.
func sourceSummary(source *api.RuleSource) *api.RuleSource {
	switch source.GetKind() {
	case "builtin", "exception", "device", "profile":
	default:
		return &api.RuleSource{Kind: "unknown"}
	}
	clean := &api.RuleSource{Kind: source.Kind, Number: max(source.Number, 0)}
	if source.Mac == "local" {
		clean.Mac = source.Mac
	} else if mac, err := net.ParseMAC(source.Mac); err == nil && len(mac) == 6 {
		clean.Mac = mac.String()
	}
	if len(source.Match) <= 48 && strings.Trim(source.Match, "abcdefghijklmnopqrstuvwxyz0123456789_-") == "" {
		clean.Match = source.Match
	}
	if clean.Match != "" && len(source.Value) <= 256 && !strings.ContainsAny(source.Value, "@?#=&") {
		clean.Value = traceLabel(source.Value)
	}
	return clean
}

func traceLabel(text string) string {
	if len(text) > 512 || !utf8.ValidString(text) || strings.Contains(text, "://") ||
		strings.ContainsAny(text, "{}\"\\") || strings.IndexFunc(text, unicode.IsControl) >= 0 {
		return ""
	}
	return text
}

func (t *routeTracker) trace(rule adapter.Rule, chain []adapter.Outbound) *api.RouteTrace {
	t.mu.RLock()
	defer t.mu.RUnlock()
	tr := &api.RouteTrace{Rule: &api.RuleSource{Kind: "unknown"}, FinalType: "unknown"}
	if rule == nil {
		tr.Rule.Kind = "default"
	} else if isRulePointer(rule) {
		tr.Index = t.index[rule]
		if tr.Index > 0 && t.book != nil {
			tr.Rule = t.book.Rules[tr.Index-1]
		}
	}
	// sing-box already resolved this chain for the connection's network.
	// Reading Selected() here could observe a later user or URLTest switch.
	for i, outbound := range chain {
		if outbound == nil {
			continue
		}
		if _, isGroup := outbound.(adapter.OutboundGroup); !isGroup {
			if i == len(chain)-1 {
				tr.FinalType = outbound.Type()
			}
			continue
		}
		hop := &api.RouteHop{Tag: traceLabel(outbound.Tag()), Type: outbound.Type(), Reason: "unknown"}
		if i+1 < len(chain) && chain[i+1] != nil {
			hop.Selected = traceLabel(chain[i+1].Tag())
		}
		if hop.Selected != "" && hop.Tag != "" {
			switch hop.Type {
			case C.TypeURLTest:
				hop.Reason = "urltest"
			case C.TypeSelector:
				if t.book != nil {
					hop.Reason = "default"
					if t.book.Manual[hop.Tag] == hop.Selected {
						hop.Reason = "manual"
					}
				}
			}
		}
		tr.Hops = append(tr.Hops, hop)
	}
	return tr
}
