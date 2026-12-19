//go:build with_gvisor

package engine

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/miekg/dns"
)

func TestGatewayDNS(t *testing.T) {
	f := newFixture(t)
	for _, tc := range []struct {
		src, gateway, answer string
		qtype                uint16
	}{
		{"192.168.1.10", "192.168.1.2", "192.168.1.100", dns.TypeA},
		{"fd00:1::11", "fd00:1::2", "fd00:1::100", dns.TypeAAAA},
	} {
		for _, network := range []string{"udp", "tcp"} {
			t.Run(network+"_"+tc.gateway, func(t *testing.T) {
				conn := f.dial(t, network, tc.src, tc.gateway, 53)
				q := new(dns.Msg).SetQuestion("printer.home.test.", tc.qtype)
				data, err := q.Pack()
				if err != nil {
					t.Fatal(err)
				}
				if network == "tcp" {
					data = append(binary.BigEndian.AppendUint16(nil, uint16(len(data))), data...)
				}
				if _, err := conn.Write(data); err != nil {
					t.Fatal(err)
				}
				var reply []byte
				if network == "tcp" {
					var n uint16
					if err := binary.Read(conn, binary.BigEndian, &n); err != nil {
						t.Fatal(err)
					}
					reply = make([]byte, n)
					if _, err := io.ReadFull(conn, reply); err != nil {
						t.Fatal(err)
					}
				} else {
					reply = make([]byte, 2048)
					n, err := conn.Read(reply)
					if err != nil {
						t.Fatal(err)
					}
					reply = reply[:n]
				}
				var response dns.Msg
				if err := response.Unpack(reply); err != nil {
					t.Fatal(err)
				}
				if !response.Response || response.Id != q.Id || response.Rcode != dns.RcodeSuccess ||
					len(response.Answer) != 1 || !strings.HasSuffix(response.Answer[0].String(), tc.answer) {
					t.Fatalf("unexpected DNS reply: %v", &response)
				}
			})
		}
	}
	if s := f.Snapshot(); len(s.Connections) != 0 {
		t.Errorf("local DNS queries escaped to a proxy: %+v", s)
	}
}

func echo(t *testing.T, c net.Conn, message []byte) {
	t.Helper()
	if n, err := c.Write(message); err != nil || n != len(message) {
		t.Fatalf("send: %d bytes: %v", n, err)
	}
	got := make([]byte, len(message))
	if _, err := io.ReadFull(c, got); err != nil || !bytes.Equal(got, message) {
		t.Fatalf("echo failed: %v, got %d bytes", err, len(got))
	}
}

func TestGatewayRoutesAndAccountsBySource(t *testing.T) {
	f := newFixture(t)
	var total int64
	for _, tc := range []struct{ network, src, dst, via string }{
		{"tcp", "192.168.1.10", "203.0.113.80", "alpha"},
		{"udp", "192.168.1.11", "203.0.113.80", "beta"},
		{"tcp", "fd00:1::11", "2001:db8::80", "beta"},
		{"udp", "fd00:1::10", "2001:db8::80", "alpha"},
	} {
		conn := f.dial(t, tc.network, tc.src, tc.dst, 6553)
		msg := []byte("private-data:" + tc.src)
		echo(t, conn, msg)
		total += int64(len(msg))
		s := f.Snapshot()
		if len(s.Connections) == 0 {
			t.Fatal("missing connection record")
		}
		record := s.Connections[0]
		if !record.Active || record.Source != tc.src || record.Destination != net.JoinHostPort(tc.dst, "6553") ||
			record.Network != tc.network || record.Outbound != tc.via {
			t.Fatalf("incorrect route for %+v: %+v", tc, record)
		}
	}
	// An in-memory echo can be received before sing's copy loop accounts
	// for the completed write. Wait for both independent directions.
	s := awaitStats(t, f.Engine, func(s Snapshot) bool {
		return s.UploadBytes == total && s.DownloadBytes == total
	})
	if !s.Running || len(s.Devices) != 4 || s.TCPConnections != 2 || s.UDPConnections != 2 ||
		s.UploadBytes != total || s.DownloadBytes != total {
		t.Fatalf("incorrect counters: %+v", s)
	}
	for _, d := range s.Devices {
		if d.TCPConnections+d.UDPConnections != 1 || d.UploadBytes != int64(len("private-data:"+d.Source)) ||
			d.DownloadBytes != d.UploadBytes {
			t.Fatalf("incorrect device totals: %+v", d)
		}
	}
	if strings.Contains(fmt.Sprint(s), "private-data:") {
		t.Fatal("snapshot contains payload data")
	}
}

func TestLocalPacketFlowDomainRouting(t *testing.T) {
	config := strings.NewReplacer(
		"192.168.1.2/24", "172.19.0.1/30", "fd00:1::2/64", "fdfe:dcba:9876::1/126",
		`{"port":53,"action":"hijack-dns"},`, `{"port":53,"action":"hijack-dns"},
		{"action":"sniff","sniffer":["http"]},
		{"domain_suffix":"unit.test","action":"route","outbound":"beta"},`,
	).Replace(fixtureConfig)
	f := newPacketFixture(t, NewPacketFlow, config)
	// A query sent to the peer of the Mac's /30 must never reach either
	// outbound. This also exercises the public packet-flow adapter.
	resolver := f.dial(t, "udp", "172.19.0.1", "172.19.0.2", 53)
	request := new(dns.Msg).SetQuestion("printer.home.test.", dns.TypeA)
	wire, err := request.Pack()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := resolver.Write(wire); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 1024)
	n, err := resolver.Read(buf)
	var answer dns.Msg
	if err != nil || answer.Unpack(buf[:n]) != nil || !answer.Response || answer.Id != request.Id || len(answer.Answer) != 1 {
		t.Fatalf("local DNS reply: %v, %v", err, &answer)
	}
	conn := f.dial(t, "tcp", "fdfe:dcba:9876::1", "2001:db8::80", 80)
	echo(t, conn, []byte("GET /not-in-telemetry HTTP/1.1\r\nHost: www.unit.test\r\n\r\n"))
	s := f.Snapshot()
	if len(s.Connections) != 1 || s.Connections[0].Domain != "www.unit.test" ||
		s.Connections[0].Outbound != "beta" || strings.Contains(fmt.Sprint(s), "not-in-telemetry") {
		t.Fatalf("incorrect domain-based routing or privacy: %+v", s)
	}
}

func awaitStats(t *testing.T, e *Engine, want func(Snapshot) bool) Snapshot {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for {
		s := e.Snapshot()
		if want(s) {
			return s
		}
		if time.Now().After(deadline) {
			t.Fatalf("counters did not settle: %+v", s)
		}
		time.Sleep(time.Millisecond)
	}
}
