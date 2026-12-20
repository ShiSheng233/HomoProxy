import Foundation
import Network
import NetworkExtension

// No provider, daemon or host app. All bytes and channel resources below
// are synthetic; the tests never create an XPC connection or a socket.
@main enum TunnelChecks {
    struct Failure: Error { let reason: String }

    static func require(_ condition: @autoclosure () -> Bool, _ reason: String) throws {
        if !condition() { throw Failure(reason: reason) }
    }

    static func profile(_ addresses: [String], mtu: Int = 1500) throws -> String {
        let inbound: [String: Any] = ["type": "tun", "address": addresses, "mtu": mtu]
        let data = try JSONSerialization.data(withJSONObject: ["inbounds": [inbound]])
        return String(decoding: data, as: UTF8.self)
    }

    static func layouts() throws {
        let v4 = "172.19.0.1/30"
        let v6 = "fdfe:dcba:9876::1/126"
        let layout = try TunnelLayout(config: profile([v4, v6]), lan: "192.168.41.73/23")
        let settings = layout.settings()
        try require(settings.mtu == 1500, "MTU")
        try require(settings.ipv4Settings?.addresses == ["172.19.0.1"], "IPv4 address")
        try require(settings.ipv4Settings?.subnetMasks == ["255.255.255.252"], "IPv4 prefix")
        try require(settings.ipv6Settings?.networkPrefixLengths == [126], "IPv6 prefix")
        try require(settings.ipv4Settings?.includedRoutes?.first?.destinationSubnetMask == "0.0.0.0", "IPv4 default")
        try require(settings.ipv6Settings?.includedRoutes?.first?.destinationNetworkPrefixLength == 0, "IPv6 default")
        let excluded = settings.ipv4Settings?.excludedRoutes ?? []
        try require(excluded.contains {
            $0.destinationAddress == "192.168.40.0" && $0.destinationSubnetMask == "255.255.254.0"
        }, "LAN exclusion must use the network, not the interface address")
        try require(excluded.contains { $0.destinationAddress == "224.0.0.0" }, "IPv4 multicast")
        let v6Excluded = settings.ipv6Settings?.excludedRoutes ?? []
        try require(v6Excluded.contains { $0.destinationAddress == "fe80::" }, "IPv6 link local")
        try require(v6Excluded.contains { $0.destinationAddress == "ff00::" }, "IPv6 multicast")
        try require(settings.dnsSettings?.matchDomains == [""], "DNS match domains")
        try require(settings.dnsSettings?.servers.first == "172.19.0.2", "IPv4 DNS")
        try require(layout.resolvers.count == 2 && IPv6Address(layout.resolvers[1]) == IPv6Address("fdfe:dcba:9876::2"), "IPv6 DNS")

        let protected = try TunnelLayout(config: profile([v4, v6]), lan:"192.168.41.0/24", lan6:["2001:db8:99::/64","fd00:3::53/128"])
        let protected6 = protected.settings().ipv6Settings?.excludedRoutes ?? []
        try require(protected6.contains { $0.destinationAddress == "2001:db8:99::" && $0.destinationNetworkPrefixLength == 64 }, "physical LAN IPv6 excluded")
        try require(protected6.contains { $0.destinationAddress == "fd00:3::53" && $0.destinationNetworkPrefixLength == 128 }, "gateway IPv6 DNS excluded")
        for invalid in ["::/0","fd00::/8","ff00::/64","fdfe:dcba:9876::/64","fdfe:dcba:9876::2/128","fe80::/64","2001:db8:99::1/64"] {
            let invalid = try? TunnelLayout(config: profile([v4, v6]), lan:"192.168.41.0/24", lan6:[invalid])
            try require(invalid == nil,"overlapping or invalid excluded prefixes")
        }
        let alternate = try TunnelLayout(config: profile(["10.253.255.1/30"]), lan: "172.19.0.0/16")
        try require(alternate.resolvers == ["10.253.255.2"], "fallback address")
        try require(alternate.settings().ipv6Settings == nil, "IPv4-only profile")
        for (config, lan) in [
            ("{}", ""), (try profile([v4]), "172.19.0.0/16"),
            (try profile([v4]), "192.168.1.1/0"), (try profile([v4]), "invalid"),
            (try profile(["172.19.0.3/30"]), ""), (try profile([v4, "fe80::1/126"]), ""),
            (try profile([v4, v6], mtu: 1200), ""), (try profile([v4], mtu: 0), ""),
            (try profile([v4]) + "\u{0}", "")
        ] {
            do {
                _ = try TunnelLayout(config: config, lan: lan)
                throw Failure(reason: "invalid layout accepted")
            } catch is TunnelFailure {}
        }
    }

    static func batches() throws {
        var ipv4 = Data(repeating: 1, count: 20)
        ipv4[0] = 0x45
        var ipv6 = Data(repeating: 2, count: 40)
        ipv6[0] = 0x60
        var large = Data(repeating: 3, count: 65_535)
        large[0] = 0x45
        let packets = [ipv4, ipv6] + Array(repeating: large, count: 9)
        var batches = 0
        var received: [NEPacket] = []
        let ok = PacketBatch.submit(packets) { data in
            guard data.count <= PacketBatch.capacity,
                  let decoded = data.withUnsafeBytes(PacketBatch.decode) else { return false }
            batches += 1
            received.append(contentsOf: decoded)
            return true
        }
        try require(ok && batches == 2 && received.map(\.data) == packets, "lossless batching")
        try require(received[0].protocolFamily == AF_INET && received[1].protocolFamily == AF_INET6, "address family")
        for data in [Data([0]), Data([0, 1, 4]), Data([0, 40, 0x60]), Data(repeating: 0, count: 42)] {
            try require(data.withUnsafeBytes(PacketBatch.decode) == nil, "malformed packet accepted")
        }
        try require(!PacketBatch.submit([Data()]) { _ in true }, "empty packet")
        try require(!PacketBatch.submit([Data(count: 65_536)]) { _ in true }, "oversized packet")
        try require(!PacketBatch.submit([ipv4]) { _ in false }, "failed write must propagate")
    }

    static func authorization() throws {
        let service = "AB12345678.dev.shisheng.homoproxy.service"
        try require(PacketBatch.serviceName(for: service) == "AB12345678.dev.shisheng.homoproxy.packets", "App Group child")
        for invalid in ["", "dev.shisheng.homoproxy.service", "ab12345678.dev.shisheng.homoproxy.service",
                        "AB12345678.another.service", service + ".invalid"] {
            try require(PacketBatch.serviceName(for: invalid) == nil, "invalid Mach service")
        }
        let ticket = Data(0..<32)
        for length in [0, 1, 31, 33] {
            let ok = PacketBatch.authorize(ticket: Data(count: length),
                                           write: { _ in fatalError("wrote an invalid ticket") },
                                           read: { _ in fatalError("invalid ticket reached the reply stage") })
            try require(!ok, "invalid ticket accepted")
        }
        for reply: UInt8 in [0, 1, 2, 255] {
            var sent = Data()
            var replies = 0
            let ok = PacketBatch.authorize(ticket: ticket, write: { raw in
                let n = min(raw.count, 3)
                sent.append(contentsOf: raw.prefix(n))
                return n
            }, read: { bytes in
                replies += 1
                guard bytes.count == 1, sent == ticket else { return -1 }
                bytes[0] = reply
                return 1
            })
            try require(ok == (reply == 1) && replies == 1 && sent == ticket, "handshake framing")
        }
        for invalid in [-1, 0, 33] {
            try require(!PacketBatch.authorize(ticket: ticket, write: { _ in invalid },
                                               read: { _ in fatalError("short write reached reply stage") }), "write failure")
            try require(!PacketBatch.authorize(ticket: ticket, write: { $0.count }, read: { _ in invalid }), "reply failure")
        }
    }

    static func streams() throws {
        func packet(_ size: Int, _ first: UInt8) -> Data {
            var bytes = Data(repeating: 123, count: size)
            bytes[0] = first
            return bytes
        }
        let small = [packet(20, 0x45), packet(40, 0x60), packet(57, 0x45)]
        let large = Array(repeating: packet(65535, 0x45), count: 9) + small
        func verify(_ packets: [Data], chunk: Int) throws {
            var encoded = Data()
            let sent = PacketBatch.submit(packets) { batch in
                PacketBatch.writeAll(batch) { slice in
                    let count = min(807, slice.count)
                    encoded.append(contentsOf: slice.prefix(count))
                    return count
                }
            }
            try require(sent && encoded.count == packets.reduce(0, { $0 + $1.count + 2 }), "stream framing")
            try require(encoded[0] == UInt8(packets[0].count >> 8) &&
                        encoded[1] == UInt8(packets[0].count & 255), "length byte order")
            var input = PacketBatch.Stream()
            var position = 0
            var result: [Data] = []
            while position < encoded.count {
                let decoded = input.receive { dst in
                    let size = min(chunk, dst.count, encoded.count - position)
                    encoded.copyBytes(to: dst, from: position..<(position + size))
                    position += size
                    return size
                }
                guard let decoded else { throw Failure(reason: "stream lost a split frame") }
                result.append(contentsOf: decoded.map(\.data))
            }
            try require(result == packets && input.buffered == 0, "coalesced or split packets changed")
            try require(input.receive { _ in 0 } == nil, "EOF ignored")
        }
        for size in [1, 2, 3, 21, 22, 23, 42, 65, 256] { try verify(small, chunk: size) }
        for size in [8191, 65536, 65537, 512 * 1024] { try verify(large, chunk: size) }
        for invalid in [Data([0, 0]), Data([0, 19]), Data([0, 20]) + packet(20, 0x60),
                        Data([0, 20]) + packet(20, 0x70)] {
            var input = PacketBatch.Stream()
            try require(input.receive { invalid.copyBytes(to: $0) } == nil, "malformed stream accepted")
        }
        var partial = PacketBatch.Stream()
        let first = partial.receive { bytes in bytes[0] = 0; return 1 }
        try require(first?.isEmpty == true && partial.buffered == 1, "split length discarded")
        try require(partial.receive { _ in -1 } == nil, "read error ignored")
    }

    static func channelLifetime() throws {
        var interrupted: [Int32] = []
        var released: [Int32] = []
        var cancelled = 0
        func synthetic() -> PacketLease {
            PacketLease(interrupt: { interrupted.append($0) }, release: { released.append($0) })
        }
        func established() throws {
            let channel = synthetic()
            try require(channel.retainConnection { [weak channel] in
                cancelled += 1
                channel?.invalidate() // reentrant terminal notification
            }, "new XPC connection rejected")
            channel.receive(81)
            try require(channel.wait(until: .now()) == 81 && cancelled == 0, "handoff closed a live channel")
            channel.receive(82)
            try require(released == [82] && channel.fd == 81, "duplicate handoff replaced the stream")
            DispatchQueue.concurrentPerform(iterations: 32) { _ in channel.invalidate() }
            try require(channel.fd < 0 && interrupted == [81] && cancelled == 1, "concurrent shutdown was not idempotent")
            try require(released == [82], "in-flight IO could reuse a closed descriptor")
            channel.receive(83)
            try require(released == [82, 83], "late reply survived cancellation")
        }
        try established()
        try require(released == [82, 83, 81], "accepted descriptor was not released exactly once")
        let timedOut = synthetic()
        try require(timedOut.retainConnection { cancelled += 1 }, "timeout setup failed")
        try require(timedOut.wait(until: .now()) < 0 && cancelled == 2, "expired request not cancelled")
        timedOut.receive(84)
        try require(released.last == 84 && timedOut.fd < 0, "expired request reopened")
        let stopped = synthetic()
        stopped.invalidate()
        try require(!stopped.retainConnection { cancelled += 1 } && cancelled == 3, "late connection retained")
        let denied = synthetic()
        try require(denied.retainConnection { cancelled += 1 }, "denial setup failed")
        denied.receive(-1)
        try require(denied.wait(until: .now()) < 0 && cancelled == 4 && interrupted == [81],
                    "denied connection retained a descriptor")
    }

    static func main() throws {
        try layouts()
        try batches()
        try authorization()
        try streams()
        try channelLifetime()
        print("本机代理的地址、路由、DNS、授权和数据传输检查通过。")
    }
}
