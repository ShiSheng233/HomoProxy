package engine

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"os"
	"slices"

	"dev.shisheng.homoproxy/gateway/api"
	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/filemanager"
)

// This grant arrives separately from the sing-box document. It is absent
// on a plain reload and never derives authority from subscription fields.
type peerGrant struct {
	hosts map[netip.Addr]bool
	local []netip.Prefix
}

func (p *platform) peerGrant(book *api.RouteBook) (*peerGrant, error) {
	if !book.GetAllowEndpointAccess() {
		if p.publishes {
			return nil, errors.New("endpoint publication was not authorized")
		}
		return nil, nil
	}
	grant := &peerGrant{hosts: make(map[netip.Addr]bool)}
	for _, raw := range book.EndpointProtected {
		if addr, err := netip.ParseAddr(raw); err == nil && addr.IsGlobalUnicast() && addr.Zone() == "" {
			grant.hosts[addr.Unmap()] = true
		} else if prefix, err := netip.ParsePrefix(raw); err == nil && prefix == prefix.Masked() && prefix.Bits() > 0 {
			grant.local = append(grant.local, prefix)
		} else {
			return nil, errors.New("invalid protected address")
		}
	}
	if len(grant.hosts) == 0 || len(grant.local) == 0 {
		return nil, errors.New("missing protected addresses")
	}
	return grant, nil
}

// Delegate construction to the official registry. Only new flows arriving
// from a peer use the guarded router. Outbound sockets, replies, DNS lookups
// and the core's original ordered rule list are not replaced.
type guardedEndpoints struct {
	adapter.EndpointRegistry
	platform *platform
	route    *option.RouteOptions
}

func (p *platform) installEndpointRegistry(ctx context.Context, opts option.Options) error {
	if len(opts.Endpoints) == 0 {
		return nil
	}
	registry := service.FromContext[adapter.EndpointRegistry](ctx)
	if registry == nil {
		return errors.New("missing endpoint registry")
	}
	service.MustRegister[adapter.EndpointRegistry](ctx, &guardedEndpoints{registry, p, opts.Route})
	return nil
}

func (r *guardedEndpoints) Create(ctx context.Context, router adapter.Router, logger log.ContextLogger, tag, kind string, options any) (adapter.Endpoint, error) {
	guard := &peerRouter{Router: router, platform: r.platform, tag: tag}
	if ts, ok := options.(*option.TailscaleEndpointOptions); ok {
		guard.exit, guard.subnets = ts.AdvertiseExitNode, ts.AdvertiseRoutes
		ctx = guard.tailscaleContext(ctx, ts.TaildropDirectory)
	}
	if r.route != nil {
		guard.index(r.route.Rules)
	}
	return r.EndpointRegistry.Create(ctx, guard, logger, tag, kind, options)
}

type peerRouter struct {
	adapter.Router
	platform *platform
	tag      string
	exit     bool
	subnets  []netip.Prefix
	explicit []peerPermission
}

type peerPermission struct {
	index     int
	limited   bool
	byAddress bool
}

func (r *peerRouter) index(rules []option.Rule) {
	for i, rule := range rules {
		d := rule.DefaultOptions
		if rule.Type != C.RuleTypeDefault || d.Invert || !slices.Contains(d.Inbound, r.tag) {
			continue
		}
		switch d.Action {
		case C.RuleActionTypeRoute, C.RuleActionTypeBypass, C.RuleActionTypeHijackDNS:
			// A generic transit rule must not turn an exit node into a
			// listener for every service on the host.
			r.explicit = append(r.explicit, peerPermission{
				index: i, limited: len(d.Port)+len(d.PortRange)+len(d.IPCIDR) > 0, byAddress: len(d.IPCIDR) > 0,
			})
		}
	}
}

var carrierGradeNAT = netip.MustParsePrefix("100.64.0.0/10")

func (r *peerRouter) allows(m adapter.InboundContext) bool {
	g := r.platform.peers.Load()
	dst := m.Destination.Addr.Unmap()
	if g == nil || m.Inbound != r.tag || !dst.IsValid() || dst.Zone() != "" || g.hosts[dst] {
		return false
	}
	if dst.Is4() {
		m.IPVersion = 4
	} else {
		m.IPVersion = 6
	}
	local := dst == netip.MustParseAddr("127.0.0.1") || dst == netip.IPv6Loopback()
	if !local {
		if !dst.IsGlobalUnicast() {
			return false
		}
		for _, prefix := range r.subnets {
			if prefix.Contains(dst) {
				return true
			}
		}
		if r.exit && !dst.IsPrivate() && !carrierGradeNAT.Contains(dst) &&
			!slices.ContainsFunc(g.local, func(p netip.Prefix) bool { return p.Contains(dst) }) {
			return true
		}
	}
	// Both user-space endpoints translate their own IP to loopback before
	// calling Route*Ex. Use the actual compiled predicates (ports, protocol,
	// CIDR and source restrictions) as a ceiling on that access. A rule
	// whose conditions cannot yet be proven does not grant access by itself.
	for _, allow := range r.explicit {
		if !local && (r.exit || !allow.byAddress) || local && (r.exit || len(r.subnets) > 0) && !allow.limited {
			continue
		}
		m.ResetRuleCache()
		if r.Router.Rules()[allow.index].Match(&m) {
			return true
		}
	}
	return false
}

func (r *peerRouter) PreMatch(m adapter.InboundContext, packet []byte) adapter.PreMatchResult {
	if r.allows(m) {
		result := r.Router.PreMatch(m, packet)
		if result.Outbound == nil || result.Outbound.Tag() != r.tag {
			return result
		}
	}
	return adapter.PreMatchResult{Action: adapter.PreMatchReject}
}

func (r *peerRouter) RouteConnectionEx(ctx context.Context, conn net.Conn, m adapter.InboundContext, onClose N.CloseHandlerFunc) {
	m.Network = N.NetworkTCP
	if !r.allows(m) {
		_ = N.CloseOnHandshakeFailure(conn, onClose, os.ErrPermission)
		return
	}
	r.Router.RouteConnectionEx(ctx, conn, m, onClose)
}

func (r *peerRouter) RoutePacketConnectionEx(ctx context.Context, conn N.PacketConn, m adapter.InboundContext, onClose N.CloseHandlerFunc) {
	m.Network = N.NetworkUDP
	if !r.allows(m) {
		_ = N.CloseOnHandshakeFailure(conn, onClose, os.ErrPermission)
		return
	}
	r.Router.RoutePacketConnectionEx(ctx, conn, m, onClose)
}

func (r *peerRouter) HijackDNSPacket(ctx context.Context, packet []byte, w N.PacketWriter, m adapter.InboundContext) {
	if r.allows(m) {
		r.Router.HijackDNSPacket(ctx, packet, w, m)
	}
}

// Tailscale's exit DNS and sing-box's own Taildrop implementation share
// PeerAPI. The latter uses filemanager.OpenRoot for all inbox operations.
// Isolate these overrides to the endpoint, never the rest of the core.
func (r *peerRouter) tailscaleContext(ctx context.Context, inbox string) context.Context {
	ctx = service.ExtendContext(ctx)
	ctx = filemanager.WithDefault(ctx, "", "", os.Getuid(), os.Getgid())
	files := service.FromContext[filemanager.Manager](ctx)
	service.MustRegister[filemanager.Manager](ctx, &noTaildrop{files, inbox})
	resolver := service.FromContext[adapter.DNSRouter](ctx)
	service.MustRegister[adapter.DNSRouter](ctx, &peerDNS{resolver, r})
	return ctx
}

type noTaildrop struct {
	filemanager.Manager
	inbox string
}

func (m *noTaildrop) MkdirAll(path string, mode os.FileMode) error {
	if path == m.inbox {
		return nil
	}
	return m.Manager.MkdirAll(path, mode)
}

func (*noTaildrop) OpenRoot(string) (*filemanager.Root, error) { return nil, os.ErrPermission }

type peerDNS struct {
	adapter.DNSRouter
	peer *peerRouter
}

func (d *peerDNS) Exchange(ctx context.Context, message *dns.Msg, options adapter.DNSQueryOptions) (*dns.Msg, error) {
	if m := adapter.ContextFrom(ctx); m != nil && m.Inbound == d.peer.tag &&
		(!d.peer.exit || d.peer.platform.peers.Load() == nil) {
		return new(dns.Msg).SetRcode(message, dns.RcodeRefused), nil
	}
	return d.DNSRouter.Exchange(ctx, message, options)
}
