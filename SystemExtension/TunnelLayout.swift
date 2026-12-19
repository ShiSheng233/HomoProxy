import Foundation
import Network
import NetworkExtension

enum TunnelFailure: LocalizedError {
    case profile, overlap, start, reload, stopped, busy, message, output

    var errorDescription: String? {
        switch self {
        case .profile: "本机代理配置无效，请在 HomoProxy 中重新应用。"
        case .overlap: "本机代理与家庭网络地址冲突，请重新生成配置。"
        case .start: "本机代理启动失败，请检查网络接口和配置。"
        case .reload: "新配置无法使用，已保留原配置。"
        case .stopped: "本机代理未连接。"
        case .busy: "本机代理正在更改连接，请稍后重试。"
        case .message: "无法读取本机代理消息。"
        case .output: "本机代理无法写回网络数据。"
        }
    }
}

// Only the generated tun section determines system settings. No subscription
// URL or credential is stored in the VPN manager or logged by the extension.
struct TunnelLayout: Equatable {
    static let configLimit = 8 * 1024 * 1024

    private struct Profile: Decodable {
        struct Inbound: Decodable {
            let type: String
            let address: [String]
            let mtu: Int
        }

        let inbounds: [Inbound]
    }

    private struct IPv4Subnet: Equatable {
        let value: UInt32
        let mask: UInt32
        let prefix: Int

        init(_ cidr: String) throws {
            let pair = cidr.split(separator: "/", omittingEmptySubsequences: false)
            guard pair.count == 2, let ip = IPv4Address(String(pair[0])), ip.interface == nil,
                  let prefix = Int(pair[1]), (8...30).contains(prefix) else {
                throw TunnelFailure.profile
            }
            self.prefix = prefix
            value = ip.rawValue.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            mask = UInt32.max << (32 - prefix)
        }

        static func format(_ address: UInt32) -> String {
            [24, 16, 8, 0].map { String((address >> $0) & 255) }.joined(separator: ".")
        }

        var network: String { Self.format(value & mask) }
        var address: String { Self.format(value) }
        var subnetMask: String { Self.format(mask) }
    }

    private let ipv4: IPv4Subnet
    private let ipv6: String?
    private let lan: IPv4Subnet?
    private struct IPv6Subnet: Equatable {
        let address: String
        let length: Int
        init(_ value:String, tunnel:String?) throws {
            let pair = value.split(separator: "/",omittingEmptySubsequences:false)
            guard pair.count == 2, let address = IPv6Address(String(pair[0])), address.interface == nil,
                  let length = Int(pair[1]), (48...128).contains(length),
                  address.isUniqueLocal || address.rawValue.first.map({ $0 & 0xe0 == 0x20 }) == true
            else { throw TunnelFailure.profile }
            let bytes = address.rawValue
            for bit in length..<128 where (bytes[bit/8] & (128 >> (bit%8))) != 0 { throw TunnelFailure.profile }
            if let tunnel, let local = IPv6Address(tunnel) {
                let other = local.rawValue
                if (0..<min(length,126)).allSatisfy({ i in
                    ((bytes[i/8] ^ other[i/8]) & (128 >> (i%8))) == 0
                }) { throw TunnelFailure.overlap }
            }
            self.address = String(pair[0])
            self.length = length
        }
    }
    private let additionalExclusions: [IPv6Subnet]
    let resolvers: [String]
    let mtu: Int

    init(config: String, lan: String, lan6: [String] = []) throws {
        guard config.utf8.count <= Self.configLimit, !config.utf8.contains(0),
              let profile = try? JSONDecoder().decode(Profile.self, from: Data(config.utf8)),
              profile.inbounds.count == 1, let inbound = profile.inbounds.first,
              inbound.type == "tun", (576...65535).contains(inbound.mtu),
              (1...2).contains(inbound.address.count) else {
            throw TunnelFailure.profile
        }
        let v4 = try IPv4Subnet(inbound.address[0])
        guard v4.prefix == 30, v4.value & 3 == 1 else { throw TunnelFailure.profile }
        let subnet = lan.isEmpty ? nil : try IPv4Subnet(lan)
        if let subnet, subnet.value & subnet.mask == v4.value & subnet.mask {
            throw TunnelFailure.overlap
        }
        self.lan = subnet
        ipv4 = v4
        mtu = inbound.mtu
        var dns = [IPv4Subnet.format(v4.value + 1)]
        if inbound.address.count == 2 {
            let pair = inbound.address[1].split(separator: "/", omittingEmptySubsequences: false)
            guard mtu >= 1280, pair.count == 2, pair[1] == "126", let ip = IPv6Address(String(pair[0])),
                  ip.interface == nil, ip.isUniqueLocal, ip.rawValue[15] & 3 == 1 else {
                throw TunnelFailure.profile
            }
            ipv6 = String(pair[0])
            var raw = ip.rawValue
            raw[15] += 1
            let words = stride(from: 0, to: 16, by: 2).map { index -> String in
                let word = UInt16(raw[index]) << 8 | UInt16(raw[index + 1])
                return String(word, radix: 16)
            }
            dns.append(words.joined(separator: ":"))
        } else {
            ipv6 = nil
        }
        guard lan6.count <= 128 else { throw TunnelFailure.profile }
        let local6 = ipv6
        additionalExclusions = try lan6.map { try IPv6Subnet($0,tunnel: local6) }
        resolvers = dns
    }

    func settings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: mtu)
        let v4 = NEIPv4Settings(addresses: [ipv4.address], subnetMasks: [ipv4.subnetMask])
        v4.includedRoutes = [.default()]
        var excluded = [
            NEIPv4Route(destinationAddress: "127.0.0.0", subnetMask: "255.0.0.0"),
            NEIPv4Route(destinationAddress: "169.254.0.0", subnetMask: "255.255.0.0"),
            NEIPv4Route(destinationAddress: "224.0.0.0", subnetMask: "240.0.0.0"),
            NEIPv4Route(destinationAddress: "255.255.255.255", subnetMask: "255.255.255.255")
        ]
        if let lan {
            excluded.append(NEIPv4Route(destinationAddress: lan.network, subnetMask: lan.subnetMask))
        }
        v4.excludedRoutes = excluded
        settings.ipv4Settings = v4
        if let ipv6 {
            let v6 = NEIPv6Settings(addresses: [ipv6], networkPrefixLengths: [126])
            v6.includedRoutes = [.default()]
            v6.excludedRoutes = [
                NEIPv6Route(destinationAddress: "::1", networkPrefixLength: 128),
                NEIPv6Route(destinationAddress: "fe80::", networkPrefixLength: 10),
                NEIPv6Route(destinationAddress: "ff00::", networkPrefixLength: 8)
            ]
            v6.excludedRoutes = (v6.excludedRoutes ?? []) + additionalExclusions.map {
                NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value:$0.length))
            }
            settings.ipv6Settings = v6
        }
        let dns = NEDNSSettings(servers: resolvers)
        dns.matchDomains = [""]
        dns.matchDomainsNoSearch = true
        settings.dnsSettings = dns
        return settings
    }
}
