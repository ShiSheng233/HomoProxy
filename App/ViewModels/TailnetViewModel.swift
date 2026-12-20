import Foundation

struct TailnetViewModel: Equatable {
    enum Tone: Equatable { case good, warning, muted, accent, normal }

    struct Metric: Equatable {
        let title: String
        let value: String
        let detail: String?
        let tone: Tone
    }

    struct Check: Equatable {
        let name: String
        let ok: Bool
    }

    struct Fact: Equatable {
        let label: String
        let value: String
    }

    struct Region: Equatable {
        let code: String
        let name: String
        let latency: String
        let v4: String
        let v6: String
        let fraction: Double
        let preferred: Bool
    }

    struct Peer: Equatable {
        let name: String
        let detail: String
        let online: Bool
        let state: String
        let path: String?
        let pathTone: Tone
        let exitNode: Bool
        let lastSeen: String?
    }

    let tag: String
    let title: String
    let subtitle: String
    let state: String
    let stateTone: Tone
    let metrics: [Metric]
    let checks: [Check]
    let nat: String?
    let checkedAt: String?
    let facts: [Fact]
    let regions: [Region]
    let peers: [Peer]
    let onlinePeers: Int
    let totalPeers: Int

    init(_ network: HP_TailscaleNetwork) {
        let running = network.state == "Running"
        let addresses = network.addresses.filter { !$0.isEmpty }
        tag = network.tag
        title = tag.isEmpty ? "Tailscale" : tag
        subtitle = [network.hostname, addresses.first ?? ""].filter { !$0.isEmpty }.joined(separator: "  ")
        state = PolicyViewModel.tailscaleState(network.state)
        stateTone = running ? .good : network.state == "NeedsLogin" ? .warning : .muted

        peers = network.peers.map { Self.peer($0, running: running) }.sorted {
            if $0.online != $1.online { return $0.online }
            if ($0.pathTone == .muted) != ($1.pathTone == .muted) { return $0.pathTone != .muted }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        onlinePeers = peers.count(where: \.online)
        totalPeers = max(Int(network.totalPeers), peers.count)

        var metrics: [Metric] = []
        if let address = addresses.first {
            metrics.append(Metric(title: "本机地址", value: address, detail: addresses.dropFirst().first, tone: .normal))
        }
        let preferred = PolicyViewModel.preferredDERP(network) { code, delay in
            Metric(title: "首选 DERP", value: code, detail: delay, tone: .accent)
        }
        if let preferred { metrics.append(preferred) }
        if running {
            metrics.append(Metric(title: "对端", value: "在线 \(onlinePeers) / \(totalPeers)", detail: nil,
                                  tone: onlinePeers > 0 ? .good : .muted))
        }
        self.metrics = metrics

        facts = [
            Fact(label: "网络", value: network.network),
            Fact(label: "本机地址", value: addresses.joined(separator: "\n")),
            Fact(label: "使用的出口节点", value: network.exitNode),
            Fact(label: "本机提供出口", value: network.advertiseExitNode ? "已发布" : ""),
            Fact(label: "已发布网段", value: network.advertisedRoutes.filter { !$0.isEmpty }.joined(separator: "、"))
        ].filter { !$0.value.isEmpty }

        guard running, network.hasReport else {
            checks = []
            nat = nil
            checkedAt = nil
            regions = []
            return
        }
        let report = network.report
        checks = [Check(name: "UDP", ok: report.udp), Check(name: "IPv4", ok: report.ipv4), Check(name: "IPv6", ok: report.ipv6)]
        nat = report.hasMappingVaries ? (report.mappingVaries ? "NAT 映射随目标变化" : "NAT 映射一致") : nil
        checkedAt = report.checkedAt > 0 ? Self.time(report.checkedAt) : nil
        regions = Self.regions(report.regions, preferred: preferred?.value)
    }

    private static func time(_ unix: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(unix)).formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN")))
    }

    private static func regions(_ samples: [HP_DerpRegion], preferred: String?) -> [Region] {
        let peak = max(1, samples.lazy.map(\.latencyUs).max() ?? 0)
        let ordered = samples.sorted { left, right in
            let first = left.code.uppercased() == preferred
            let second = right.code.uppercased() == preferred
            if first != second { return first }
            if (left.latencyUs > 0) != (right.latencyUs > 0) { return left.latencyUs > 0 }
            return left.latencyUs < right.latencyUs
        }
        return ordered.map { sample in
            let code = sample.code.uppercased()
            let name = code.isEmpty && sample.name.isEmpty ? "#\(sample.id)" : sample.name
            return Region(code: code, name: name, latency: PolicyViewModel.latency(sample.latencyUs) ?? "—",
                          v4: PolicyViewModel.latency(sample.v4Us) ?? "—", v6: PolicyViewModel.latency(sample.v6Us) ?? "—",
                          fraction: Double(max(0, sample.latencyUs)) / Double(peak), preferred: code == preferred)
        }
    }

    private static func peer(_ peer: HP_TailscalePeer, running: Bool) -> Peer {
        let addresses = peer.addresses.filter { !$0.isEmpty }
        let name = peer.name.isEmpty ? addresses.first ?? "名称未知" : peer.name
        let detail = ([peer.os] + addresses.dropFirst(peer.name.isEmpty ? 1 : 0)).filter { !$0.isEmpty }.joined(separator: "  ")
        let online = running && peer.online
        let path = PolicyViewModel.peerPath(peer, connected: running)
        let tone: Tone
        switch online && peer.active ? peer.path : "" {
        case "direct": tone = .good
        case "derp", "peer-relay": tone = .accent
        default: tone = .muted
        }
        let seen = running && !online && peer.lastSeen > 0 ? "上次在线 " + time(peer.lastSeen) : nil
        return Peer(name: name, detail: detail, online: online, state: !running ? "状态未知" : online ? "在线" : "离线",
                    path: path, pathTone: tone, exitNode: peer.exitNode, lastSeen: seen)
    }
}
