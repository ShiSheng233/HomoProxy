package engine

import (
	"strings"
	"sync"
	"time"

	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
)

type failureKind uint8

const (
	ignoredFailure failureKind = iota
	dnsFailure
	proxyFailure
)

// One second per bucket. No log messages, query names, addresses, outbound
// tags or error strings are retained, even during an extended outage.
type failureWindow struct {
	mu      sync.Mutex
	start   time.Time
	buckets [60]struct{ second, dns, proxy int64 }
}

func (w *failureWindow) WriteMessage(level log.Level, message string) {
	// The platform callback in sing-box 1.14 also receives low-level
	// messages even when the factory's own console threshold is error.
	if level != log.LevelError {
		return
	}
	if kind := classifyFailure(message); kind != ignoredFailure {
		w.add(kind, time.Now())
	}
}

func (w *failureWindow) add(kind failureKind, now time.Time) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.start.IsZero() {
		w.start = now
	}
	second := max(int64(now.Sub(w.start)/time.Second), 0)
	b := &w.buckets[second%int64(len(w.buckets))]
	if b.second > second {
		return
	}
	if b.second != second {
		b.second, b.dns, b.proxy = second, 0, 0
	}
	switch kind {
	case dnsFailure:
		b.dns++
	case proxyFailure:
		b.proxy++
	}
}

func (w *failureWindow) counts(now time.Time) (dns, proxy int64) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.start.IsZero() {
		return
	}
	second := int64(now.Sub(w.start) / time.Second)
	for _, b := range w.buckets {
		if age := second - b.second; age >= 0 && age < int64(len(w.buckets)) {
			dns += b.dns
			proxy += b.proxy
		}
	}
	return
}

// Match only the originating components in sing-box 1.14.10 (dns/router.go
// and route/conn.go). A second message such as "router: process DNS packet"
// may describe the same failure. Unknown formats fail silent, not positive.
func classifyFailure(message string) failureKind {
	if len(message) > 4096 || strings.ContainsAny(message, "\n\r") {
		return ignoredFailure
	}
	// The colored level and clock are followed by an optional request ID.
	if strings.HasPrefix(message, "\x1b[") || strings.HasPrefix(message, "ERROR[") {
		_, message, _ = strings.Cut(message, "] ")
		if strings.HasPrefix(message, "[") {
			_, message, _ = strings.Cut(message, "] ")
		}
	}
	tag, body, ok := strings.Cut(message, ": ")
	if !ok {
		return ignoredFailure
	}
	summary, cause, ok := strings.Cut(body, ": ")
	if !ok || cause == "" {
		return ignoredFailure
	}
	switch tag {
	case "dns":
		if !strings.HasPrefix(summary, "exchange failed for ") && !strings.HasPrefix(summary, "lookup failed for ") {
			return ignoredFailure
		}
		if strings.Contains(summary, "<empty query>") || ignoredCause(cause) {
			return ignoredFailure
		}
		return dnsFailure
	case "connection":
		target, outbound, ok := strings.Cut(summary, " using outbound/")
		if !ok || !(strings.HasPrefix(target, "open connection to ") ||
			strings.HasPrefix(target, "open packet connection to ") || target == "listen packet connection") {
			return ignoredFailure
		}
		kind, name, ok := strings.Cut(outbound, "[")
		if !ok || !strings.HasSuffix(name, "]") || ignoredCause(cause) {
			return ignoredFailure
		}
		// A failure resolving a server is already reported by the DNS router.
		if strings.Contains(cause, "lookup ") || strings.Contains(cause, "exchange failed for ") {
			return ignoredFailure
		}
		switch kind {
		case C.TypeSOCKS, C.TypeHTTP, C.TypeShadowsocks, C.TypeSnell, C.TypeVMess, C.TypeTrojan,
			C.TypeNaive, C.TypeSSH, C.TypeShadowTLS, C.TypeVLESS, C.TypeAnyTLS, C.TypeHysteria,
			C.TypeHysteria2, C.TypeTUIC:
			return proxyFailure
		}
	}
	return ignoredFailure
}

func ignoredCause(cause string) bool {
	lower := strings.ToLower(cause)
	for _, token := range []string{
		"canceled", "cancelled", "closed network connection", "closed pipe", "router closed",
		"packet dropped", "rejected", "bypassed", "nxdomain", "no such host", "empty result",
		"noerror", "formerr", "cache-only",
	} {
		if strings.Contains(lower, token) {
			return true
		}
	}
	return lower == "refused" || lower == "eof"
}
