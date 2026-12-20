#if DEBUG
import Foundation

/// Self-contained Xcode fixtures. No daemon, URLSession, VPN manager or user preferences.
enum PreviewState {
    case ready, conflict, inactive
}

private final class PreviewStore: WorkspaceStore {
    var draft: Workspace
    init(_ draft: Workspace) { self.draft = draft }
    func load() throws -> Workspace { draft }
    func save(_ workspace: Workspace) throws { draft = workspace }
}

@MainActor private final class PreviewProxy: LocalProxy {
    var connected = false
    var title: String { connected ? "已连接" : "未连接" }
    func start(_ config: HP_LocalSettings) async throws { connected = true }
    func reload(_ config: HP_LocalSettings) async throws {}
    func stop() { connected = false }
}

private actor PreviewGateway: GatewayTransport {
    var state: HP_Status
    init(_ value: HP_Status) { self.state = value }
    func status() async throws -> HP_Status { state }
    func watch(_ receive: @Sendable @escaping (HP_Status) async -> Void) async throws { await receive(state) }
    func apply(_ value: HP_Change) async throws -> HP_Status {
        state.config = value.config
        state.revision += 1
        return state
    }
    func action(_ value: HP_Action) async throws -> HP_Status { state }
    func testLatency(_ request: HP_LatencyRequest) async throws -> HP_LatencyReply {
        try await Task.sleep(for: .milliseconds(350))
        return HP_LatencyReply.with { $0.results = request.tags.map(LatencyViewModel.preview) }
    }
    func local() async throws -> HP_LocalSettings { HP_LocalSettings() }
}

extension HomeViewModel {
    static func preview(_ scene: PreviewState = .ready, fileRouting: Bool = false) -> HomeViewModel {
        let tv = "02:34:56:78:01:23"
        let phone = "02:34:56:78:01:24"
        let printer = "02:34:56:78:01:25"
        let items = [tv, phone, printer] + (26...30).map { "02:34:56:78:01:\($0)" }
        var base = Workspace()
        base.settings = GatewaySettings(port:"en0",host:"192.168.1.10",router:"192.168.1.1",vm:"192.168.1.2",
            dns:"192.168.1.1",first:"192.168.1.100",last:"192.168.1.180",
            devices:[tv: Policy(alias:"客厅电视",icon:"appletv",fixed:"192.168.1.32",managed:true,outbound:"影音"),
                     phone: Policy(alias:"iPhone",icon:"iphone",managed:true),
                     printer: Policy(alias:"书房打印机",icon:"printer")],
            rules:[RoutingRule(mac:tv,kind:"domain_suffix",value:"video.example",outbound:"影音"),
                   RoutingRule(kind:"ip_cidr",value:"192.168.1.0/24",outbound:"直连")])
        let extras: [(String, String, Bool)] = [
            ("MacBook Air", "laptopcomputer", true), ("iPad Pro","ipad",true),
            ("客厅音箱","hifispeaker",false), ("游戏主机","gamecontroller",true), ("走廊灯","lightbulb",false)
        ]
        for (index, item) in extras.enumerated() {
            base.settings.devices[items[index+3]] = Policy(alias:item.0,icon:item.1,managed:item.2)
        }
        base.settings.selections["影音"] = "东京"
        base.profile = """
        {
          // 网口由 HomoProxy 管理
          "inbounds": [{"type":"tun","tag":"tun-in"}],
          "route": {
            "auto_detect_interface": true,
            "rules": [
              {"domain_suffix":"video.example","outbound":"影音"},
              {"domain_suffix":"music.example","outbound":"日常"},
              {"domain_suffix":"games.example","outbound":"新加坡"}
            ],
            "final": "直连"
          },
          "endpoints": [{"type":"tailscale","tag":"家庭网络"}],
          "outbounds": [
            {"type": "direct", "tag": "直连"},
            {"type": "socks", "tag": "东京", "server": "192.0.2.1", "server_port": 1080},
            {"type": "socks", "tag": "大阪", "server": "192.0.2.2", "server_port": 1080},
            {"type": "http", "tag": "新加坡", "server": "192.0.2.3", "server_port": 8080},
            {"type": "socks", "tag": "香港", "server": "192.0.2.4", "server_port": 1080},
            {"type": "http", "tag": "洛杉矶", "server": "192.0.2.5", "server_port": 8080},
            {"type": "selector", "tag": "影音", "outbounds": ["东京", "大阪", "新加坡", "香港", "洛杉矶", "直连"]},
            {"type": "urltest", "tag": "自动选择", "outbounds": ["香港", "新加坡", "东京"]},
            {"type": "selector", "tag": "日常", "outbounds": ["自动选择", "香港", "直连"]}
          ]
        }
        """
        let now: Int64 = 1_800_000_000
        let previewReport = HP_TailscaleReport.with { report in
            report.checkedAt = now - 40
            report.udp = true; report.ipv4 = true; report.ipv6 = true; report.mappingVaries = false
            let samples: [(String,String,Int64,Int64)] = [
                ("hkg","Hong Kong", 13300, 15200), ("nrt","Tokyo", 43000, 38700),
                ("sin","Singapore", 47100, 0), ("syd","Sydney", 118000, 121100),
                ("lax","Los Angeles", 166100, 163800), ("fra","Frankfurt", 193700, 0)
            ]
            report.regions = samples.enumerated().map { index, item in
                HP_DerpRegion.with {
                    $0.id = UInt32(index + 1); $0.code = item.0; $0.name = item.1
                    $0.v4Us = item.2; $0.v6Us = item.3
                    $0.latencyUs = item.3 > 0 ? min(item.2, item.3) : item.2
                }
            }
        }
        base.fileRouting = fileRouting ? true : nil
        base.updated = Date(timeIntervalSince1970:TimeInterval(now-600))
        var state = HP_Status()
        state.revision = 6
        state.ports = [HP_Port.with {
            $0.name = "en0"; $0.displayName = "以太网"; $0.kind = "ethernet"
            $0.up = true; $0.ipv4 = ["192.168.1.10/24"]
        }]
        state.config = base.settings.wire
        state.fileRouting = fileRouting
        state.running = scene != .inactive
        state.ready = state.running
        state.vmMac = "02:34:56:78:09:12"
        state.dhcpEnabled = scene == .ready
        state.dhcpReady = scene == .ready
        state.ipv6Ready = state.running
        state.routerSeen = state.running
        if scene == .conflict { state.fault = "发现另一台 DHCP 服务器 192.168.1.1，已暂停分配" }
        if state.running {
            let addresses = [32,116,129,117,121,134,138,142]
            let hosts = ["Living-Room-TV","iPhone","Office-Printer","MacBook-Air","iPad-Pro","Home-Speaker","Console","Hall-Light"]
            state.devices = items.enumerated().map { i,key in
                HP_Device.with {
                    $0.mac = key; $0.ipv4 = "192.168.1.\(addresses[i])"; $0.hostname = hosts[i]
                    $0.ipv6 = ["2001:db8::\(i + 10)"]; $0.expires = now + 6400
                    $0.lastSeen = now - Int64(i * 300)
                    let managed = base.settings.devices[key]?.managed == true
                    $0.granted = managed; $0.seen4 = managed; $0.seen6 = i == 0; $0.advertised = managed
                }
            }
            state.traffic.running = true
            state.traffic.tailscale = [HP_TailscaleNetwork.with {
                $0.tag = "家庭网络"; $0.state = "Running"; $0.network = "Home"
                $0.hostname = "Mac-mini"; $0.addresses = ["100.64.0.10", "fd7a:115c:a1e0::10"]
                $0.homeDerp = "hkg"; $0.totalPeers = 3
                $0.report = previewReport
                $0.peers = [
                    HP_TailscalePeer.with { $0.name = "MacBook Air"; $0.os = "macOS"; $0.addresses = ["100.64.0.11"]; $0.online = true; $0.active = true; $0.path = "direct" },
                    HP_TailscalePeer.with { $0.name = "iPhone"; $0.os = "iOS"; $0.addresses = ["100.64.0.12"]; $0.online = true; $0.active = true; $0.path = "derp"; $0.derp = "nrt" },
                    HP_TailscalePeer.with { $0.name = "NAS"; $0.os = "Linux"; $0.addresses = ["100.64.0.13"]; $0.lastSeen = now - 3000 }
                ]
            }]
            for i in [0,1,3,4,6] {
                let sample = HP_Source.with {
                    $0.source = state.devices[i].ipv4; $0.tcpConnections = i == 0 ? 6 : (i == 1 ? 3 : 1)
                    $0.udpConnections = i == 0 ? 2 : 1
                    $0.downloadBytes = 500_000_000; $0.uploadBytes = 20_000_000
                }
                state.traffic.devices.append(sample)
            }
            state.traffic.downloadBytes = 2_345_671_234; state.traffic.uploadBytes = 91_821_773
            state.traffic.tcpConnections = 12; state.traffic.udpConnections = 6
            state.traffic.groups = [
                HP_Group.with { $0.tag = "影音"; $0.type = "selector"; $0.candidates = ["东京","大阪","新加坡","香港","洛杉矶","直连"]; $0.selected = "东京" },
                HP_Group.with { $0.tag = "自动选择"; $0.type = "urltest"; $0.candidates = ["香港","新加坡","东京"]; $0.selected = "香港" },
                HP_Group.with { $0.tag = "日常"; $0.type = "selector"; $0.candidates = ["自动选择","香港","直连"]; $0.selected = "自动选择" }
            ]
            let samples: [(device: Int, host: String, outbound: String)] = [
                (0, "video.example", "东京"), (1, "photos.example", "直连"), (3, "music.example", "香港"),
                (0, "cdn.video.example", "东京"), (6, "games.example", "新加坡"), (4, "printer.local", "直连"),
                (1, "music.example", "香港"), (0, "video.example", "东京"), (0, "images.example", "东京"),
                (3, "printer.local", "直连"), (0, "auth.example", "东京"), (1, "photos.example", "直连"),
                (4, "music.example", "香港"), (0, "images.example", "东京"), (0, "video.example", "东京"),
                (6, "games.example", "新加坡"), (1, "chat.example", "直连"), (0, "cdn.video.example", "东京"),
                (3, "mail.example", "直连"), (1, "music.example", "香港")
            ]
            for (i, sample) in samples.enumerated() {
                let flow = HP_Flow.with {
                    $0.id = Int64(i+1); $0.source = state.devices[sample.device].ipv4
                    $0.domain = sample.host; $0.outbound = sample.outbound
                    $0.destination = sample.host == "printer.local" ? "192.168.1.129:631" : "203.0.113.\(i+1):443"
                    $0.network = i%3 == 0 ? "udp" : "tcp"
                    if sample.host.hasSuffix("video.example") || sample.host == "printer.local" {
                        let index = sample.host == "printer.local" ? 1 : 0
                        let rule = base.settings.rules[index]
                        $0.trace.rule.kind = "exception"; $0.trace.rule.number = Int32(index + 1)
                        $0.trace.rule.mac = rule.mac; $0.trace.rule.match = rule.kind; $0.trace.rule.value = rule.value
                    } else if sample.device == 0 {
                        $0.trace.rule.kind = "device"; $0.trace.rule.mac = tv
                    } else if sample.outbound == "直连" {
                        $0.trace.rule.kind = "default"
                    } else {
                        $0.trace.rule.kind = "profile"; $0.trace.rule.number = sample.outbound == "香港" ? 2 : 3
                        $0.trace.rule.match = "domain_suffix"; $0.trace.rule.value = sample.host
                    }
                    if sample.outbound == "东京" {
                        $0.trace.hops = [HP_RouteHop.with {
                            $0.tag = "影音"; $0.selected = "东京"; $0.reason = "manual"; $0.type = "selector"
                        }]
                    } else if sample.outbound == "香港" {
                        $0.trace.hops = [
                            HP_RouteHop.with { $0.tag = "日常"; $0.selected = "自动选择"; $0.reason = "default"; $0.type = "selector" },
                            HP_RouteHop.with { $0.tag = "自动选择"; $0.selected = "香港"; $0.reason = "urltest"; $0.type = "urltest" }
                        ]
                    }
                    $0.trace.finalType = sample.outbound == "直连" ? "direct" : sample.outbound == "新加坡" ? "http" : "socks"
                    $0.active = i < 18; $0.startedAt = now - Int64(i*3)
                    $0.downloadBytes = Int64(5721412/(i+1)); $0.uploadBytes = Int64(121459/(i+1))
                }
                state.traffic.connections.append(flow)
            }
        }
        state.events = [HP_Event.with {
            $0.category = "DHCP"; $0.level = scene == .conflict ? "warning" : "info"
            $0.time = now - 90; $0.message = scene == .conflict ? state.fault : "已启用地址分配"
        }, HP_Event.with { $0.time = now - 300; $0.category = "网关"; $0.message = "VM 地址已就绪"; $0.level = "info" }]
        let model = HomeViewModel(gateway:PreviewGateway(state),store:PreviewStore(base),tunnel:PreviewProxy(),preview:true)
        model.receive(state)
        return model
    }

    func priorSample() -> HomeViewModel {
        let sample = HomeViewModel.preview()
        var current = status
        let rates: [Int64] = [4_820_000, 352_000, 78_000, 12_400, 0]
        for i in current.traffic.devices.indices {
            let rate = rates.indices.contains(i) ? rates[i] : 0
            current.traffic.devices[i].downloadBytes -= rate
            current.traffic.devices[i].uploadBytes -= rate / 40
        }
        sample.receive(current)
        return sample
    }
}
#endif
