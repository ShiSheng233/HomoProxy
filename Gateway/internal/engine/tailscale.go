package engine

import (
	"cmp"
	"context"
	"maps"
	"net/netip"
	"slices"
	"strings"
	"time"

	"dev.shisheng.homoproxy/gateway/api"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/tailscale/ipn"
	"github.com/sagernet/tailscale/ipn/ipnstate"
	"github.com/sagernet/tailscale/net/netcheck"
	"github.com/sagernet/tailscale/tailcfg"
	"github.com/sagernet/tailscale/tsnet"
	"google.golang.org/protobuf/proto"
)

const (
	tailnetRefresh = 3 * time.Second
	tailnetLimit   = 16
	peerLimit      = 256
	totalPeerLimit = 512
)

type tailscaleBackend interface {
	Status() *ipnstate.Status
	Prefs() ipn.PrefsView
}

type tailnetSource struct {
	tag     string
	backend tailscaleBackend
	report  func() *api.TailscaleReport
}

// Engine.control serializes Snapshot with start and close. Keep only the
// small projected response between requests, never the backend's raw status.
type tailnetCache struct {
	sources []tailnetSource
	next    time.Time
	data    []*api.TailscaleNetwork
	login   string
}

func (c *tailnetCache) attach(endpoints []adapter.Endpoint) {
	for _, endpoint := range endpoints {
		if ep, ok := endpoint.(interface{ Server() *tsnet.Server }); ok {
			if backend := ep.Server().ExportLocalBackend(); backend != nil {
				c.sources = append(c.sources, tailnetSource{tag: endpoint.Tag(), backend: backend,
					report: func() *api.TailscaleReport {
						conn, network := backend.MagicConn(), backend.NetMapNoPeers()
						if conn == nil || network == nil {
							return nil
						}
						return relayReport(conn.GetLastNetcheckReport(context.Background()), network.DERPMap)
					}})
			}
		}
		if len(c.sources) == tailnetLimit {
			break
		}
	}
}

func (c *tailnetCache) snapshot(now time.Time) ([]*api.TailscaleNetwork, string) {
	if len(c.sources) == 0 {
		return nil, ""
	}
	if !now.Before(c.next) {
		c.data, c.login = nil, ""
		remaining := totalPeerLimit
		for _, source := range c.sources {
			// Status reads local engine state only. Do not ping or run netcheck.
			status := source.backend.Status()
			if status == nil {
				continue
			}
			if c.login == "" {
				c.login = tailscaleLoginURL(status.BackendState, status.AuthURL)
			}
			network := summarizeTailnet(source.tag, status, source.backend.Prefs(), min(remaining, peerLimit))
			if source.report != nil && status.BackendState == "Running" {
				network.Report = source.report()
			}
			c.data = append(c.data, network)
			remaining -= len(network.Peers)
		}
		c.next = now.Add(tailnetRefresh)
	}
	results := make([]*api.TailscaleNetwork, len(c.data))
	for i, network := range c.data {
		results[i] = proto.CloneOf(network)
	}
	return results, c.login
}

// Netcheck may cover just a subset of regions on incremental updates.
// Never substitute an older minimum for the sample's timestamp, label a
// missing probe as zero milliseconds, or export the observed WAN endpoints.
func relayReport(sample *netcheck.Report, dm *tailcfg.DERPMap) *api.TailscaleReport {
	if sample == nil || sample.Now.IsZero() {
		return nil
	}
	out := &api.TailscaleReport{CheckedAt: sample.Now.Unix(), Udp: sample.UDP, Ipv4: sample.IPv4, Ipv6: sample.IPv6}
	if varies, known := sample.MappingVariesByDestIP.Get(); known {
		out.MappingVaries = &varies
	}
	for id, delay := range sample.RegionLatency {
		if id <= 0 || id > 65535 || delay <= 0 {
			continue
		}
		row := &api.DerpRegion{Id: uint32(id), LatencyUs: max(1, delay.Microseconds()),
			V4Us: max(0, sample.RegionV4Latency[id].Microseconds()), V6Us: max(0, sample.RegionV6Latency[id].Microseconds())}
		if dm != nil && dm.Regions[id] != nil {
			row.Code = regionCode(dm.Regions[id].RegionCode)
			row.Name = tailnetLabel(dm.Regions[id].RegionName)
		}
		out.Regions = append(out.Regions, row)
	}
	slices.SortFunc(out.Regions, func(a, b *api.DerpRegion) int {
		return cmp.Or(cmp.Compare(a.LatencyUs, b.LatencyUs), cmp.Compare(a.Id, b.Id))
	})
	out.Regions = out.Regions[:min(128, len(out.Regions))]
	return out
}

func tailnetLabel(raw string) string {
	if len(raw) > 128 || strings.ContainsAny(raw, "@?#=:/") {
		return ""
	}
	return traceLabel(raw)
}

func regionCode(raw string) string {
	if len(raw) > 32 || strings.Trim(raw, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != "" {
		return ""
	}
	return raw
}

func nodeAddresses(addresses []netip.Addr) []string {
	var result []string
	for _, addr := range addresses {
		if addr.IsGlobalUnicast() && addr.Zone() == "" {
			result = append(result, addr.Unmap().String())
		}
		if len(result) == 4 {
			break
		}
	}
	return result
}

func peerName(p *ipnstate.PeerStatus) string {
	if name := tailnetLabel(p.HostName); name != "" {
		return name
	}
	label, _, _ := strings.Cut(p.DNSName, ".")
	return tailnetLabel(label)
}

// magicsock populates Relay even for idle and directly connected peers.
// CurAddr and PeerRelay are exclusive transport hints, not display values.
func peerPath(p *ipnstate.PeerStatus) (path, derp string) {
	if !p.Active || p.CurAddr != "" && p.PeerRelay != "" {
		return "", ""
	}
	if p.CurAddr != "" {
		return "direct", ""
	}
	if p.PeerRelay != "" {
		return "peer-relay", ""
	}
	if region := regionCode(p.Relay); region != "" {
		return "derp", region
	}
	return "", ""
}

func summarizeTailnet(tag string, s *ipnstate.Status, prefs ipn.PrefsView, limit int) *api.TailscaleNetwork {
	n := &api.TailscaleNetwork{Tag: traceLabel(tag), State: tailnetLabel(s.BackendState),
		Addresses: nodeAddresses(s.TailscaleIPs), TotalPeers: int32(min(len(s.Peer), 1<<31-1))}
	if s.CurrentTailnet != nil {
		n.Network = tailnetLabel(s.CurrentTailnet.Name)
	}
	if s.Self != nil {
		n.HomeDerp, n.Hostname = regionCode(s.Self.Relay), peerName(s.Self)
		if len(n.Addresses) == 0 {
			n.Addresses = nodeAddresses(s.Self.TailscaleIPs)
		}
	}
	if prefs.Valid() {
		n.AdvertiseExitNode = prefs.AdvertisesExitNode()
		for _, prefix := range prefs.AdvertiseRoutes().All() {
			if prefix.IsValid() && prefix.Bits() > 0 {
				n.AdvertisedRoutes = append(n.AdvertisedRoutes, prefix.String())
			}
			if len(n.AdvertisedRoutes) == 32 {
				break
			}
		}
	}
	if s.ExitNodeStatus != nil && len(s.ExitNodeStatus.TailscaleIPs) > 0 {
		if addr := s.ExitNodeStatus.TailscaleIPs[0].Addr(); addr.IsValid() {
			n.ExitNode = addr.String()
		}
	}
	if limit <= 0 {
		return n
	}
	rank := func(p *ipnstate.PeerStatus) int {
		switch {
		case p == nil:
			return 4
		case p.ExitNode:
			return 0
		case p.Active:
			return 1
		case p.Online:
			return 2
		default:
			return 3
		}
	}
	peers := slices.SortedFunc(maps.Values(s.Peer), func(a, b *ipnstate.PeerStatus) int {
		if order := cmp.Compare(rank(a), rank(b)); order != 0 || a == nil {
			return order
		}
		return cmp.Or(cmp.Compare(a.HostName, b.HostName), cmp.Compare(a.ID, b.ID))
	})
	for _, peer := range peers {
		if peer == nil || len(n.Peers) == limit {
			break
		}
		row := &api.TailscalePeer{Name: peerName(peer), Os: tailnetLabel(peer.OS), Online: peer.Online,
			Active: peer.Active, ExitNode: peer.ExitNode, Addresses: nodeAddresses(peer.TailscaleIPs)}
		if s.BackendState == "Running" {
			row.Path, row.Derp = peerPath(peer)
		}
		if !peer.LastSeen.IsZero() {
			row.LastSeen = peer.LastSeen.Unix()
		}
		if peer.ExitNode && row.Name != "" {
			n.ExitNode = row.Name
		}
		n.Peers = append(n.Peers, row)
	}
	return n
}
