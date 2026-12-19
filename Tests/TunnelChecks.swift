import Foundation
import Network
import NetworkExtension

// This target does not link the provider, the Go archive or the host app.
// It only creates settings in memory and checks the packet codec.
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

    static func main() throws {
        try layouts()
        try batches()
        print("本机代理的地址、路由、DNS 和数据包检查通过。")
    }
}
