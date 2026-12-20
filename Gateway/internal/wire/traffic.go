// Package wire is the only mapping between sing-box runtime counters and protobuf.
package wire

import (
	"dev.shisheng.homoproxy/gateway/api"
	"dev.shisheng.homoproxy/gateway/internal/engine"
)

func Traffic(s engine.Snapshot) *api.Traffic {
	r := &api.Traffic{Running: s.Running, UploadBytes: s.UploadBytes, DownloadBytes: s.DownloadBytes, TcpConnections: s.TCPConnections, UdpConnections: s.UDPConnections, CurrentNode: s.CurrentNode, LastError: s.LastError, DnsFailures: s.DNSFailures, ProxyFailures: s.ProxyFailures}
	r.TailscaleLoginUrl = s.TailscaleLoginURL
	r.Tailscale = s.Tailscale
	for _, d := range s.Devices {
		r.Devices = append(r.Devices, &api.Source{Source: d.Source, UploadBytes: d.UploadBytes, DownloadBytes: d.DownloadBytes, TcpConnections: d.TCPConnections, UdpConnections: d.UDPConnections})
	}
	for _, c := range s.Connections {
		r.Connections = append(r.Connections, &api.Flow{Trace: c.Trace, Id: c.ID, Source: c.Source, Destination: c.Destination, Domain: c.Domain, Network: c.Network, Outbound: c.Outbound, StartedAt: c.StartedAt, Active: c.Active, UploadBytes: c.UploadBytes, DownloadBytes: c.DownloadBytes})
	}
	for _, g := range s.Groups {
		r.Groups = append(r.Groups, &api.Group{Tag: g.Tag, Type: g.Type, Candidates: g.Candidates, Selected: g.Selected, SelectedUdp: g.SelectedUDP})
	}
	return r
}
