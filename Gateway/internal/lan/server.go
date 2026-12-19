package lan

import (
	"bytes"
	"errors"
	"fmt"
	"maps"
	"net/netip"
	"slices"
	"sync"
	"time"
)

const (
	defaultLease = 12 * time.Hour
	neighborLife = 30 * time.Minute
	maxDevices   = 1024
	maxNeighbors = 8192
	maxOffers    = 256
	maxPool      = 65536
)

type neighbor struct {
	mac     MAC
	expires time.Time
	routed  bool
}

type client struct {
	hostname        string
	lastSeen        time.Time
	ipv4, linkLocal netip.Addr
	hint            netip.Addr
	checkAt         time.Time
	seen4, seen6    bool
	lastRA          time.Time
}

type Server struct {
	dns6      netip.Addr
	mu        sync.Mutex
	cfg       Config
	local     HostIdentity
	linkLocal netip.Addr
	broadcast netip.Addr
	stopped   bool
	nextGC    time.Time

	// An address conflict latches the interface off. A new Server must
	// probe from scratch when the user has corrected the conflict.
	bound                 bool
	conflict              MAC
	probes, announces     int
	nextARP               time.Time
	dadStarted, ipv6Ready bool
	dadUntil              time.Time
	conflict6             MAC
	routers               map[netip.Addr]routerInfo
	routerDNS             map[dnsSource]time.Time

	dhcpReady      bool
	otherDHCP      netip.Addr
	discoveryCount int
	discoverAt     time.Time
	discoveryID    uint32
	poolExhausted  bool
	nextCandidate  netip.Addr
	reserved       map[netip.Addr]MAC
	protected      map[netip.Addr]bool
	leases         map[MAC]Lease
	allocated      map[netip.Addr]MAC
	declined       map[netip.Addr]time.Time
	offers         map[MAC]*offer
	tentative      map[netip.Addr]MAC
	clients        map[MAC]*client
	neighbors      map[netip.Addr]neighbor
}

// Validate checks both the identity of the selected network and DHCP settings.
// The dynamic range may include reserved addresses; they are always skipped.
func Validate(c Config) error {
	if !c.MAC.Valid() {
		return errors.New("invalid virtual gateway MAC")
	}
	if !c.Prefix.IsValid() || !c.Prefix.Addr().Is4() || c.Prefix.Bits() < 1 || c.Prefix.Bits() > 29 {
		return errors.New("an IPv4 subnet with usable addresses for Mac, gateway, router and clients is required")
	}
	if !usable(c.Prefix, c.VM) || !usable(c.Prefix, c.Router) || !usable(c.Prefix, c.Host) ||
		c.VM == c.Host || c.VM == c.Router || c.Host == c.Router {
		return errors.New("the Mac, VM and original router need three distinct IPv4 addresses in the selected subnet")
	}
	if !c.DNS.Is4() || !c.DNS.IsGlobalUnicast() || c.DNS == c.VM || c.DNS == c.Host ||
		(c.Prefix.Contains(c.DNS) && !usable(c.Prefix, c.DNS)) {
		return errors.New("independent IPv4 DNS is required for unmanaged devices")
	}
	if !usable(c.Prefix, c.First) || !usable(c.Prefix, c.Last) || c.Last.Less(c.First) ||
		u32(c.Last.AsSlice())-u32(c.First.AsSlice()) >= maxPool {
		return fmt.Errorf("invalid IPv4 DHCP pool (maximum %d addresses)", maxPool)
	}
	if c.Lease != 0 && (c.Lease < 8*time.Second || c.Lease/time.Second > 1<<32-1) {
		return errors.New("lease duration must fit a DHCP lifetime and allow separate renewal and rebinding times")
	}
	if len(c.Policies) > maxDevices || len(c.Excluded) > maxPool {
		return errors.New("too many policies or exclusions")
	}
	taken := map[netip.Addr]bool{c.VM: true, c.Host: true, c.Router: true, c.DNS: true}
	for _, ip := range c.Excluded {
		if !usable(c.Prefix, ip) {
			return fmt.Errorf("excluded address %s is outside this subnet", ip)
		}
		taken[ip] = true
	}
	for m, p := range c.Policies {
		if !m.Valid() || m == c.MAC {
			return fmt.Errorf("invalid client address %s", m)
		}
		if !p.Fixed.IsValid() {
			continue
		}
		if !usable(c.Prefix, p.Fixed) || taken[p.Fixed] {
			return fmt.Errorf("unavailable reserved address %s", p.Fixed)
		}
		taken[p.Fixed] = true
	}
	return nil
}

func usable(p netip.Prefix, ip netip.Addr) bool {
	return ip.Is4() && ip.IsGlobalUnicast() && p.Contains(ip) &&
		ip != p.Masked().Addr() && ip != broadcastOf(p)
}

func broadcastOf(p netip.Prefix) netip.Addr {
	return v4(u32(p.Masked().Addr().AsSlice()) | (^uint32(0) >> p.Bits()))
}

// New starts in a tentative state. Call Tick immediately, then roughly every
// 100–250 ms. A restart requires a new instance and the last durable State.
func New(cfg Config, state State) (*Server, error) {
	if err := Validate(cfg); err != nil {
		return nil, err
	}
	s := &Server{
		clients: make(map[MAC]*client), neighbors: make(map[netip.Addr]neighbor),
		routers: make(map[netip.Addr]routerInfo), routerDNS: make(map[dnsSource]time.Time),
		leases: make(map[MAC]Lease), allocated: make(map[netip.Addr]MAC),
		offers: make(map[MAC]*offer), tentative: make(map[netip.Addr]MAC),
		declined: make(map[netip.Addr]time.Time),
	}
	s.install(cfg)
	if len(state.Leases) > maxDevices || len(state.LinkHints) > maxDevices || len(state.Declined) > maxPool+maxDevices {
		return nil, errors.New("invalid saved DHCP table size")
	}
	for _, l := range state.Leases {
		if !l.MAC.Valid() || l.MAC == cfg.MAC || !usable(cfg.Prefix, l.IP) || l.IP == cfg.VM ||
			l.IP == cfg.Router || l.IP == cfg.Host || l.Expires.IsZero() || len(l.ClientID) > 255 ||
			len(l.Hostname) > 255 || s.allocated[l.IP].Valid() || s.leases[l.MAC].IP.IsValid() {
			return nil, fmt.Errorf("invalid or duplicate saved lease for %s", l.IP)
		}
		// The storage layer supplies active leases. Apply the same ownership
		// check as Configure when a reservation was edited while stopped.
		if owner := s.reserved[l.IP]; owner.Valid() && owner != l.MAC {
			return nil, fmt.Errorf("%s still leased to %s", l.IP, l.MAC)
		}
		l.ClientID = bytes.Clone(l.ClientID)
		l.Hostname = safeHostname([]byte(l.Hostname))
		s.leases[l.MAC] = l
		s.allocated[l.IP] = l.MAC
		s.clients[l.MAC] = &client{lastSeen: l.LastSeen, hostname: l.Hostname}
	}
	for m, ip := range state.LinkHints {
		if !cfg.Policies[m].Managed || !ip.IsLinkLocalUnicast() || !ip.Is6() || ip.Zone() != "" || ip == s.linkLocal {
			continue
		}
		d := s.clients[m]
		if d == nil {
			if len(s.clients) >= maxDevices {
				continue
			}
			d = &client{}
			s.clients[m] = d
		}
		d.hint = ip
	}
	for ip, until := range state.Declined {
		if !usable(cfg.Prefix, ip) || until.IsZero() {
			return nil, fmt.Errorf("invalid saved quarantine for %s", ip)
		}
		s.declined[ip] = until
	}
	return s, nil
}

func (s *Server) install(c Config) {
	c.Prefix = c.Prefix.Masked()
	c.Policies = maps.Clone(c.Policies)
	c.Excluded = slices.Clone(c.Excluded)
	if c.Lease == 0 {
		c.Lease = defaultLease
	}
	s.cfg = c
	s.linkLocal = LinkLocal(c.MAC)
	s.dns6 = DNS6(c.MAC)
	s.broadcast = broadcastOf(c.Prefix)
	s.reserved = make(map[netip.Addr]MAC)
	s.protected = map[netip.Addr]bool{c.VM: true, c.Host: true, c.Router: true, c.DNS: true}
	for _, ip := range c.Excluded {
		s.protected[ip] = true
	}
	for m, p := range c.Policies {
		if p.Fixed.IsValid() {
			s.reserved[p.Fixed] = m
		}
	}
	s.poolExhausted = false
	if !s.nextCandidate.IsValid() || s.nextCandidate.Less(c.First) || c.Last.Less(s.nextCandidate) {
		s.nextCandidate = c.First
	}
}

// Configure changes client settings without reassigning active leases. Address
// or interface changes require Shutdown and re-probing with a new Server.
func (s *Server) Configure(c Config, now time.Time) (Result, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out Result
	if s.stopped {
		return out, errors.New("gateway is stopped")
	}
	if err := Validate(c); err != nil {
		return out, err
	}
	if err := s.local.Validate(c); err != nil {
		return out, err
	}
	old := s.cfg
	if c.MAC != old.MAC || c.VM != old.VM || c.Host != old.Host || c.Prefix.Masked() != old.Prefix || c.Router != old.Router {
		return out, errors.New("network identity changed; restart the gateway and check the selected network")
	}
	for mac, p := range c.Policies {
		if l := s.leases[s.allocated[p.Fixed]]; p.Fixed.IsValid() && l.MAC.Valid() && l.MAC != mac && now.Before(l.Expires) {
			return out, fmt.Errorf("%s still leased to %s", p.Fixed, l.MAC)
		}
		if n, ok := s.neighbors[p.Fixed]; ok && n.mac != mac && now.Before(n.expires) {
			return out, fmt.Errorf("%s already in use", p.Fixed)
		}
	}
	for m, dev := range s.clients {
		if !c.IPv6 || !c.Policies[m].Managed {
			s.withdraw(&out, m, dev)
		}
		if old.Policies[m].Managed != c.Policies[m].Managed && dev.linkLocal.IsValid() {
			out.Dirty = true
		}
		if old.Policies[m] != c.Policies[m] {
			dev.seen4, dev.seen6 = false, false
		}
		if !c.IPv6 {
			dev.seen6 = false
		}
	}
	for ip, n := range s.neighbors {
		if old.Policies[n.mac] != c.Policies[n.mac] || (ip.Is6() && !c.IPv6) {
			n.routed = false
			s.neighbors[ip] = n
		}
	}
	if c.DHCP != old.DHCP {
		s.dhcpReady = false
		s.otherDHCP = netip.Addr{}
		s.discoveryCount = 0
		s.discoverAt = time.Time{}
	}
	if c.IPv6 != old.IPv6 {
		s.dadStarted, s.ipv6Ready = false, false
		s.conflict6 = MAC{}
		clear(s.routers)
		clear(s.routerDNS)
	}
	s.install(c)
	// A proxy-only edit can arrive between DISCOVER and REQUEST. Preserve
	// the transaction, its outstanding ARP probes and its original expiry
	// unless this client would now receive a different offer.
	for mac, o := range s.offers {
		policy := s.cfg.Policies[mac]
		if !s.dhcpReady || !now.Before(o.until) || old.Policies[mac] != policy ||
			old.Lease != s.cfg.Lease || (!policy.Managed && old.DNS != s.cfg.DNS) ||
			!s.available(mac, o.ip, now) {
			s.removeOffer(mac)
		}
	}
	s.maintain(&out, now)
	return out, nil
}

func (s *Server) Tick(now time.Time) Result {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out Result
	s.maintain(&out, now)
	return out
}

func (s *Server) maintain(out *Result, now time.Time) {
	if s.stopped {
		return
	}
	s.gc(out, now)
	if s.conflict.Valid() {
		return
	}
	s.checkGateway(out, now)
	if s.cfg.IPv6 && !s.conflict6.Valid() {
		s.maintainIPv6(out, now)
	}
	if s.cfg.DHCP && !s.otherDHCP.IsValid() {
		s.checkDHCP(out, now)
		if s.dhcpReady {
			s.checkOffers(out, now)
		}
	}
}

// Shutdown stops all service and emits targeted IPv6 router and DNS
// withdrawals. Send the frames before closing the virtual network interface.
func (s *Server) Shutdown(now time.Time) Result {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out Result
	if s.stopped {
		return out
	}
	s.gc(&out, now)
	s.stopRouting(&out)
	s.stopped = true
	return out
}

func (s *Server) stopRouting(out *Result) {
	for m, d := range s.clients {
		s.withdraw(out, m, d)
		d.seen4, d.seen6 = false, false
	}
	s.bound, s.dhcpReady, s.ipv6Ready = false, false, false
	clear(s.offers)
	clear(s.tentative)
}

func (s *Server) State() State {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := State{Declined: maps.Clone(s.declined)}
	for m, c := range s.clients {
		if s.cfg.Policies[m].Managed && c.hint.IsLinkLocalUnicast() {
			if out.LinkHints == nil {
				out.LinkHints = make(map[MAC]netip.Addr)
			}
			out.LinkHints[m] = c.hint
		}
	}
	for _, l := range s.leases {
		l.ClientID = bytes.Clone(l.ClientID)
		out.Leases = append(out.Leases, l)
	}
	slices.SortFunc(out.Leases, func(a, b Lease) int { return a.IP.Compare(b.IP) })
	return out
}

func (s *Server) Status(now time.Time) Status {
	s.mu.Lock()
	defer s.mu.Unlock()
	res := Status{
		VMReady: s.bound, DHCPReady: s.dhcpReady, IPv6Ready: s.ipv6Ready,
		VMConflict: s.conflict, OtherDHCP: s.otherDHCP, IPv6Conflict: s.conflict6,
		PoolExhausted: s.poolExhausted,
	}
	for _, r := range s.routers {
		if now.Before(r.until) {
			res.RouterSeen = true
			res.HighPriorityRA = res.HighPriorityRA || r.high
		}
	}
	for key, until := range s.routerDNS {
		if now.Before(until) && !slices.Contains(res.RouterDNS, key.dns) {
			res.RouterDNS = append(res.RouterDNS, key.dns)
		}
	}
	slices.SortFunc(res.RouterDNS, netip.Addr.Compare)
	byMAC := make(map[MAC]*Device)
	for m, d := range s.clients {
		rec := &Device{MAC: m, Hostname: d.hostname, LastSeen: d.lastSeen, Managed: s.cfg.Policies[m].Managed}
		if l, ok := s.leases[m]; ok && now.Before(l.Expires) {
			rec.IPv4, rec.LeaseUntil, rec.Granted = l.IP, l.Expires, l.Managed
		}
		byMAC[m] = rec
	}
	for m, p := range s.cfg.Policies {
		if byMAC[m] == nil {
			byMAC[m] = &Device{MAC: m, Managed: p.Managed}
		}
	}
	for ip, n := range s.neighbors {
		d := byMAC[n.mac]
		if d == nil || !now.Before(n.expires) {
			continue
		}
		cl := s.clients[n.mac]
		if ip.Is4() {
			if cl.ipv4 == ip {
				d.IPv4 = ip
				d.Seen4 = s.bound && cl.seen4 && n.routed
			}
		} else {
			d.IPv6 = append(d.IPv6, ip)
			if ip == cl.linkLocal {
				d.LinkLocal = ip
				d.Advertised = !cl.lastRA.IsZero() && now.Before(cl.lastRA.Add(raLifetime))
			}
			d.Seen6 = d.Seen6 || (s.ipv6Ready && cl.seen6 && n.routed)
		}
	}
	for _, d := range byMAC {
		slices.SortFunc(d.IPv6, netip.Addr.Compare)
		res.Devices = append(res.Devices, *d)
	}
	slices.SortFunc(res.Devices, func(a, b Device) int { return bytes.Compare(a.MAC[:], b.MAC[:]) })
	return res
}

func (s *Server) gc(out *Result, now time.Time) {
	if now.Before(s.nextGC) {
		return
	}
	s.nextGC = now.Add(250 * time.Millisecond)
	for m, l := range s.leases {
		if !now.Before(l.Expires) {
			s.removeLease(out, m)
		}
	}
	for ip, t := range s.declined {
		if !now.Before(t) {
			delete(s.declined, ip)
			s.poolExhausted = false
			out.Dirty = true
		}
	}
	for m, p := range s.offers {
		if !now.Before(p.until) {
			s.removeOffer(m)
		}
	}
	for ip, n := range s.neighbors {
		if !now.Before(n.expires) {
			if d := s.clients[n.mac]; d != nil && d.linkLocal == ip {
				d.linkLocal = netip.Addr{}
				d.lastRA = time.Time{}
			}
			delete(s.neighbors, ip)
		}
	}
	for m, c := range s.clients {
		if _, ok := s.leases[m]; !ok && !s.cfg.Policies[m].Managed && now.Sub(c.lastSeen) > 24*time.Hour && s.offers[m] == nil {
			delete(s.clients, m)
		}
	}
	for ip, r := range s.routers {
		if !now.Before(r.until) {
			delete(s.routers, ip)
		}
	}
	for k, t := range s.routerDNS {
		if !now.Before(t) {
			delete(s.routerDNS, k)
		}
	}
}

func (s *Server) touch(mac MAC, now time.Time) *client {
	if s.local.MACs[mac] {
		return nil
	}
	c := s.clients[mac]
	if c == nil {
		if len(s.clients) >= maxDevices {
			return nil
		}
		c = &client{}
		s.clients[mac] = c
	}
	c.lastSeen = now
	return c
}

// learn never replaces a live owner merely because another Ethernet source
// claimed its address. A return path exists only after a managed IP packet.
func (s *Server) learn(mac MAC, ip netip.Addr, routed bool, now time.Time) bool {
	if s.local.MACs[mac] || s.hostIP(ip) {
		return false
	}
	if ip.Is4() {
		if !usable(s.cfg.Prefix, ip) || ip == s.cfg.VM || ip == s.cfg.Router {
			return false
		}
		if owner := s.allocated[ip]; owner.Valid() && owner != mac {
			return false
		}
		if owner := s.reserved[ip]; owner.Valid() && owner != mac {
			return false
		}
		if owner := s.tentative[ip]; owner.Valid() && owner != mac {
			return false
		}
		if now.Before(s.declined[ip]) {
			return false
		}
		if routed {
			if l, ok := s.leases[mac]; ok && now.Before(l.Expires) && l.IP != ip {
				return false
			}
			if fixed := s.cfg.Policies[mac].Fixed; fixed.IsValid() && fixed != ip && s.allocated[ip] != mac {
				return false
			}
		}
	} else if !validV6Source(ip) || ip == s.linkLocal || ip == s.dns6 {
		return false
	}
	n, ok := s.neighbors[ip]
	if ok && now.Before(n.expires) && n.mac != mac {
		return false
	}
	if !ok && len(s.neighbors) >= maxNeighbors {
		return false
	}
	c := s.touch(mac, now)
	if c == nil {
		return false
	}
	if ip.Is4() {
		if c.ipv4 != ip && (routed || !c.ipv4.IsValid() || s.allocated[ip] == mac) {
			if old := s.neighbors[c.ipv4]; old.mac == mac {
				old.routed = false
				s.neighbors[c.ipv4] = old
			}
			c.ipv4 = ip
			c.seen4 = false
		}
		c.seen4 = c.seen4 || routed
	} else {
		if ip.IsLinkLocalUnicast() && c.linkLocal != ip {
			c.linkLocal = ip
			c.hint = ip
			c.lastRA = time.Time{}
		}
		c.seen6 = c.seen6 || routed
	}
	s.neighbors[ip] = neighbor{mac, now.Add(neighborLife), routed || (n.routed && n.mac == mac && now.Before(n.expires))}
	return true
}
