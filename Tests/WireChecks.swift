import Foundation
import SwiftProtobuf

// Exercise real Swift/Go serializers without a live gRPC socket or an app host.
// The three invocations share only synthetic files in an ephemeral directory.
enum WireChecks {
    static func run(mode: String, directory: String) throws {
        let dir = URL(fileURLWithPath: directory)
        if mode == "--encode" {
            var value = HP_Change()
            value.revision = 501
            value.config = try GatewaySettings(port:"en6",host:"192.168.87.10",router:"192.168.87.1",vm:"192.168.87.2",
                dns:"192.168.87.1",first:"192.168.87.50",last:"192.168.87.95",
                devices:["00:11:22:33:44:55":Policy(alias:"客厅电视",managed:true,outbound:"direct")],
                rules:[RoutingRule(mac:"local",kind:"domain",value:"home.invalid",outbound:"direct")])
                .validated().wire
            var dns = DNSSettingsViewModel(profile: ProxyProfile.direct)
            dns.mode = .custom
            dns.servers = [.init(tag: "upstream", kind: .udp, address: "192.0.2.53")]
            dns.hosts = [.init(domain: "Printer.home.arpa.", addresses: ["192.168.87.22"]),
                         .init(domain: "nas.home.arpa", addresses: ["fd00:87::23"])]
            value.singBox = try dns.applying(to: ProxyProfile.direct)
            value.fileRouting = true
            value.allowEndpointAccess = true
            try value.serializedData().write(to:dir.appending(path:"change.pb"))
            let command = HP_TunnelCommand.with {
                $0.action = "reload"
                $0.lanIpv6 = ["2001:db8:87::/64","fd00:abcd::53/128"]
            }
            try command.serializedData().write(to:dir.appending(path:"command.pb"))
            return
        }
        let status = try HP_Status(serializedBytes:Data(contentsOf:dir.appending(path:"status.pb")))
        let local = try HP_LocalSettings(serializedBytes:Data(contentsOf:dir.appending(path:"local.pb")))
        let reply = try HP_TunnelReply(serializedBytes:Data(contentsOf:dir.appending(path:"reply.pb")))
        guard status.ready && status.config.vm == "192.168.87.2" && status.revision == 502 &&
                status.linkEpoch == "ethernet-epoch" && status.desiredRunning &&
                local.lanIpv6 == ["2001:db8:87::/64","fd00:abcd::53/128"] && local.ticket.count == 32 &&
                status.devices.first?.ipv6.first == "fd00::1234" && status.dhcpReady && status.droppedPackets == 41 &&
                status.traffic.uploadBytes == 8_000_000_001 && status.traffic.groups.first?.selected == "direct" &&
                status.traffic.connections.first?.network == "udp" && status.traffic.proxyFailures == 4 &&
                status.traffic.dnsFailures == 8 && reply.ok && status.fileRouting && status.localAttached else {
            throw Validation.message("Swift 与 Go 的状态字段不一致。")
        }
        guard let network = status.localTraffic.tailscale.first, network.homeDerp == "hkg",
              network.report.hasMappingVaries, !network.report.mappingVaries,
              network.report.regions.first?.latencyUs == 14300, network.peers.first?.derp == "nrt" else {
            throw Validation.message("Tailscale 地区、延迟或设备路径丢失。")
        }
        let trace = TraceViewModel(status.traffic.connections[0])
        guard trace.rule == "例外规则 #1", trace.scope == "本机", trace.condition?.contains("home.invalid") == true,
              trace.steps.map(\.reason) == ["手动选择", "自动选择"], trace.steps.map(\.selected) == ["影音","direct"],
              trace.final == "直连" else { throw Validation.message("连接的规则来源或策略组路径丢失。") }
        print("Swift 和 Go 双向 Protobuf 与分流路径检查通过。")
    }
}
