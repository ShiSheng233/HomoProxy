// Package engine embeds sing-box for a single packet source. The LAN gateway
// supplies raw IP packets. The Network Extension supplies its own utun socket.
package engine

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"sync"
	"sync/atomic"

	"dev.shisheng.homoproxy/gateway/api"
	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/protocol/group"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/json"
	"github.com/sagernet/sing/service"
)

var ErrNotRunning = errors.New("sing-box is not running")

// Engine serializes configuration changes separately from packet delivery.
// Packets keep flowing while a replacement gateway instance starts.
type Engine struct {
	control sync.Mutex
	active  atomic.Pointer[instance]
	host    host
	write   func([]byte) error
	socket  *tunnelSocket
	local   bool
	closed  bool
	traffic accounting
	fault   atomic.Pointer[string]
}

// Keep the system dependencies of the embedded core explicit. In-memory
// tests replace the protocol registry, interface monitor and egress lookup.
type host struct {
	context  func(*platform) context.Context
	lookup   func(string) (*net.Interface, error)
	describe func(net.Interface) (control.Interface, error)
}

func systemHost() host {
	return host{
		context: func(p *platform) context.Context {
			ctx := include.Context(context.Background())
			return service.ContextWith[adapter.PlatformInterface](ctx, p)
		},
		lookup:   physicalPort,
		describe: control.InterfaceFromNet,
	}
}

type instance struct {
	core        *box.Box
	platform    *platform
	routes      *routeTracker
	config      string
	cancel      context.CancelFunc
	diagnostics failureWindow
}

// New creates an in-memory LAN gateway. writePacket can be called concurrently.
// The packet is valid until writePacket returns. The callback must not re-enter
// the control methods, which wait for pending writes during shutdown.
func New(writePacket func([]byte) error) *Engine {
	return &Engine{host: systemHost(), write: writePacket}
}

// NewPacketFlow connects Apple's public NEPacketTunnelFlow API using the same
// IP stack as the gateway. It neither looks up nor opens a kernel tunnel.
func NewPacketFlow(writePacket func([]byte) error) *Engine {
	return &Engine{host: systemHost(), write: writePacket, local: true}
}

// NewTunnel holds its own duplicate of the Network Extension's utun socket.
// Each core gets a separate, short-lived duplicate to allow rollback.
func NewTunnel(fd int) (*Engine, error) {
	socket, err := duplicateTunnel(fd)
	if err != nil {
		return nil, err
	}
	return &Engine{host: systemHost(), socket: socket, local: true}, nil
}

// Check performs sing-box parsing and construction without starting an
// interface, opening listeners, or fetching remote rule sets.
func Check(config string) error {
	candidate, err := prepare(config, nil)
	if err != nil {
		return err
	}
	return candidate.close()
}

func prepare(config string, owner *Engine) (*instance, error) {
	h := systemHost()
	if owner != nil {
		h = owner.host
	}
	p := &platform{owner: owner}
	ctx, cancel := context.WithCancel(h.context(p))
	opts, err := json.UnmarshalExtendedContext[option.Options](ctx, []byte(config))
	if err != nil {
		cancel()
		return nil, fmt.Errorf("decode sing-box configuration: %w", err)
	}
	if owner != nil {
		if err := h.validateManaged(opts, owner.local); err != nil {
			cancel()
			return nil, err
		}
		if h.describe != nil {
			p.monitor = &portMonitor{name: opts.Route.DefaultInterface, host: h}
		}
	}
	// With a platform interface sing-box's console writer defaults to
	// io.Discard. A profile must not redirect it to a file or stderr.
	if service.FromContext[adapter.PlatformInterface](ctx) == nil {
		cancel()
		return nil, errors.New("missing embedded platform interface")
	}
	opts.Log = &option.LogOptions{Level: "error"}
	core, err := box.New(box.Options{Options: opts, Context: ctx})
	if err != nil {
		cancel()
		return nil, fmt.Errorf("initialize sing-box: %w", err)
	}
	next := &instance{core: core, platform: p, cancel: cancel, config: config}
	if owner != nil {
		if core.Router().NeedFindNeighbor() {
			// UDP DNS interception can skip sing-box's neighbor lookup. The
			// compiler expands DNS ownership predicates to source CIDRs.
			if owner.local || needsNeighborDNS(opts.DNS.Rules) {
				_ = next.close()
				return nil, errors.New("device lookup requires gateway routing rules")
			}
			p.neighbors.prefixes = opts.Inbounds[0].Options.(*option.TunInboundOptions).Address
		}
		// Passing PlatformLogWriter into box.New also enables the on-disk
		// cache. Attach after construction to keep diagnostics in memory.
		core.LogFactory().AttachPlatformWriter(&next.diagnostics)
		next.routes = newRouteTracker(&owner.traffic, core.Router().Rules())
		core.Router().AppendTracker(next.routes)
	}
	return next, nil
}

// Both interfaces are externally managed. In particular, an imported profile
// must never cause a second kernel TUN or take ownership of the host routes.
func (h host) validateManaged(opts option.Options, local bool) error {
	if !tun.WithGVisor {
		return errors.New("sing-box requires the with_gvisor build tag")
	}
	if len(opts.Inbounds) != 1 || opts.Inbounds[0].Type != "tun" {
		return errors.New("expected exactly one managed tun inbound")
	}
	in := opts.Inbounds[0].Options.(*option.TunInboundOptions)
	if in.Stack != "gvisor" || in.AutoRoute || in.AutoRedirect || in.Platform != nil {
		return errors.New("managed tun requires gvisor and external network configuration")
	}
	if len(in.Address) == 0 || in.MTU < 576 || in.MTU > 65535 {
		return errors.New("managed tun requires an address and an MTU between 576 and 65535")
	}
	for _, prefix := range in.Address {
		if prefix.Addr().Is6() && in.MTU < 1280 {
			return errors.New("IPv6 requires an MTU of at least 1280")
		}
		// A /32 would make the gateway itself the broadcast address in
		// sing-tun, causing queries sent to its DNS address to bounce back.
		if !local && prefix.Addr().Is4() && tun.BroadcastAddr([]netip.Prefix{prefix}) == prefix.Addr() {
			return errors.New("gateway address must be a host on the LAN subnet")
		}
	}
	if opts.Route == nil || opts.Route.DefaultInterface == "" || opts.Route.AutoDetectInterface {
		return errors.New("a fixed outbound network interface is required")
	}
	name := opts.Route.DefaultInterface
	if _, err := h.port(name); err != nil {
		return err
	}
	for _, outbound := range opts.Outbounds {
		if redirectsPort(outbound.Options, name) {
			return errors.New("outbound overrides the selected network interface")
		}
	}
	// Without an explicit DNS server, sing-box falls back to the host
	// resolver, which the local packet tunnel may already have replaced.
	if opts.DNS == nil || len(opts.DNS.Servers) == 0 {
		return errors.New("an explicit DNS server is required for managed tunnels")
	}
	for _, dns := range opts.DNS.Servers {
		if dns.Type == "local" || dns.Type == "dhcp" || dns.Type == "mdns" || redirectsPort(dns.Options, name) {
			return errors.New("DNS overrides the selected network interface")
		}
	}
	for i := range opts.HTTPClients {
		if redirectsPort(&opts.HTTPClients[i], name) {
			return errors.New("HTTP client overrides the selected network interface")
		}
	}
	for _, rules := range opts.Route.RuleSet {
		if client := rules.RemoteOptions.HTTPClient; client != nil && redirectsPort(client, name) {
			return errors.New("rule-set client overrides the selected network interface")
		}
	}
	return nil
}

func redirectsPort(value any, name string) bool {
	typed, ok := value.(option.DialerOptionsWrapper)
	if !ok {
		return false
	}
	d := typed.TakeDialerOptions()
	return d.BindInterface != "" && d.BindInterface != name || d.Inet4BindAddress != nil ||
		d.Inet6BindAddress != nil || d.NetNs != "" || d.NetworkStrategy != nil || d.TCPMultiPath
}

func (s *instance) start() error {
	// box.Start closes its own resources on failure, but a failed neighbor
	// resolver is normally just logged. Never route with missing identities.
	if err := s.core.Start(); err != nil {
		return err
	}
	if s.core.Router().NeedFindNeighbor() && s.core.Router().NeighborResolver() == nil {
		_ = s.close()
		return errors.New("gateway device lookup unavailable")
	}
	return nil
}

func (s *instance) close() error {
	if s.platform.lan != nil {
		s.platform.lan.retire()
	}
	s.cancel()
	return s.core.Close()
}

// StartOrReload is the compatibility entry point without rule provenance.
func (e *Engine) StartOrReload(config string) error {
	return e.StartTraced(config, nil)
}

// StartTraced starts a new instance or updates an existing one. A failed
// replacement leaves the old gateway serving traffic. A utun must have only
// one reader, so on a failed start it is reopened with the previous config.
func (e *Engine) StartTraced(config string, book *api.RouteBook) error {
	e.control.Lock()
	defer e.control.Unlock()
	if e.closed {
		return net.ErrClosed
	}
	if e.socket == nil && e.write == nil {
		return e.fail(errors.New("missing LAN packet writer"))
	}
	old := e.active.Load()
	if old != nil && old.config == config {
		// The source order can change even when the compiled rules are
		// identical, e.g. if a device-specific exception became inactive.
		if err := old.setBook(book, old); err != nil {
			return e.fail(err)
		}
		e.fault.Store(nil)
		return nil
	}
	next, err := prepare(config, e)
	if err != nil {
		return e.fail(err)
	}
	if err := next.setBook(book, old); err != nil {
		_ = next.close()
		return e.fail(err)
	}
	// Both documents have now passed sing-box's parser, the host's interface
	// policy and full core construction. A selector-only edit needs no second
	// packet reader and must not tear down unrelated TCP sessions.
	if old != nil {
		if tag, target, ok := selectorChange(old.config, config); ok {
			if err := next.close(); err != nil {
				return e.fail(err)
			}
			old.routes.mu.Lock()
			defer old.routes.mu.Unlock()
			if err := e.selectLocked(tag, target); err != nil {
				return err
			}
			old.routes.book = next.routes.book
			old.platform.neighbors.publish(next.platform.neighbors.current.Load())
			old.config = config
			return nil
		}
	}
	if old != nil && e.socket != nil {
		e.active.Store(nil)
		if err := old.close(); err != nil {
			_ = next.close()
			return e.restore(old, fmt.Errorf("close old tunnel: %w", err))
		}
	}
	if err := next.start(); err != nil {
		next.cancel()
		err = fmt.Errorf("start sing-box: %w", err)
		if old != nil && e.socket != nil {
			return e.restore(old, err)
		}
		return e.fail(err)
	}
	e.fault.Store(nil)
	e.active.Store(next)
	if old != nil && e.socket == nil {
		if err := old.close(); err != nil {
			// The new configuration is already live. Surface cleanup failures
			// without telling the caller to roll back a successful update.
			e.fail(fmt.Errorf("close previous gateway: %w", err))
		}
	}
	return nil
}

func (e *Engine) restore(previous *instance, cause error) error {
	old, err := prepare(previous.config, e)
	if err == nil {
		old.routes.book = previous.routes.book
		old.platform.neighbors.publish(previous.platform.neighbors.current.Load())
		err = old.start()
		if err == nil {
			e.active.Store(old)
			return e.fail(cause)
		}
		old.cancel()
	}
	return e.fail(errors.Join(cause, fmt.Errorf("restore previous tunnel: %w", err)))
}

// Input consumes one packet starting at its IPv4 or IPv6 header. The caller
// may reuse the buffer immediately after return.
func (e *Engine) Input(packet []byte) error {
	current := e.active.Load()
	if current == nil {
		return ErrNotRunning
	}
	if current.platform.lan == nil {
		return errors.New("the local tunnel reads packets directly from utun")
	}
	return current.platform.lan.inject(packet)
}

// Select changes only a manual selector. Automatic groups remain managed
// by sing-box and cannot be forced into an inconsistent state.
func (e *Engine) Select(tag, outbound string) error {
	e.control.Lock()
	defer e.control.Unlock()
	current := e.active.Load()
	if current == nil {
		return ErrNotRunning
	}
	current.routes.mu.Lock()
	defer current.routes.mu.Unlock()
	if err := e.selectLocked(tag, outbound); err != nil {
		return err
	}
	if book := current.routes.book; book != nil {
		if book.Manual == nil {
			book.Manual = make(map[string]string)
		}
		book.Manual[tag] = outbound
	}
	return nil
}

func (e *Engine) selectLocked(tag, outbound string) error {
	current := e.active.Load()
	if current == nil {
		return ErrNotRunning
	}
	ob, _ := current.core.Outbound().Outbound(tag)
	g, ok := ob.(*group.Selector)
	if !ok {
		return e.fail(fmt.Errorf("no manual selector named %q", tag))
	}
	if !slices.Contains(g.All(), outbound) || !g.SelectOutbound(outbound) {
		return e.fail(fmt.Errorf("outbound %q is not a candidate for %q", outbound, tag))
	}
	e.fault.Store(nil)
	return nil
}

func (e *Engine) fail(err error) error {
	message := err.Error()
	e.fault.Store(&message)
	return err
}

// Close is idempotent. A closed Engine must be replaced before starting again.
func (e *Engine) Close() error {
	e.control.Lock()
	defer e.control.Unlock()
	if e.closed {
		return nil
	}
	e.closed = true
	var err error
	if current := e.active.Swap(nil); current != nil {
		err = current.close()
	}
	if e.socket != nil {
		err = errors.Join(err, e.socket.close())
	}
	if err != nil {
		return e.fail(err)
	}
	return nil
}
