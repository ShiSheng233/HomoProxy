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
    func snapshot() async throws -> HP_Traffic { HP_Traffic() }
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
    func local() async throws -> HP_LocalSettings { HP_LocalSettings() }
}

extension HomeViewModel {
    static func preview(_ scene: PreviewState = .ready) -> HomeViewModel {
        let tv = "02:34:56:78:01:23"
        let phone = "02:34:56:78:01:24"
        let printer = "02:34:56:78:01:25"
        let items = [tv, phone, printer]
        var base = Workspace()
        base.settings = GatewaySettings(port:"en0",host:"192.168.1.10",router:"192.168.1.1",vm:"192.168.1.2",
            dns:"192.168.1.1",first:"192.168.1.100",last:"192.168.1.180",
            devices:[tv: Policy(alias:"客厅电视",icon:"appletv",fixed:"192.168.1.32",managed:true,outbound:"影音"),
                     phone: Policy(alias:"iPhone",icon:"iphone",managed:true),
                     printer: Policy(alias:"书房打印机",icon:"printer")],
            rules:[RoutingRule(mac:tv,kind:"domain_suffix",value:"video.example",outbound:"影音"),
                   RoutingRule(kind:"ip_cidr",value:"192.168.1.0/24",outbound:"直连")])
        base.profile = """
        {
          "outbounds": [
            {"type": "direct", "tag": "直连"},
            {"type": "socks", "tag": "东京", "server": "192.0.2.1", "server_port": 1080},
            {"type": "selector", "tag": "影音", "outbounds": ["东京", "直连"]}
          ],
          "route": {"final": "直连"}
        }
        """
        let now = Int64(Date().timeIntervalSince1970)
        base.updated = Date(timeIntervalSince1970:TimeInterval(now-600))
        var state = HP_Status()
        state.revision = 6
        state.ports = [HP_Port.with {
            $0.name = "en0"; $0.displayName = "以太网"; $0.kind = "ethernet"
            $0.up = true; $0.ipv4 = ["192.168.1.10/24"]
        }]
        state.config = base.settings.wire
        state.running = scene != .inactive
        state.ready = state.running
        state.vmMac = "02:34:56:78:09:12"
        state.dhcpEnabled = scene == .ready
        state.dhcpReady = scene == .ready
        state.ipv6Ready = state.running
        state.routerSeen = state.running
        if scene == .conflict { state.fault = "发现另一台 DHCP 服务器 192.168.1.1，已暂停分配" }
        if state.running {
            state.devices = items.enumerated().map { i,key in
                HP_Device.with {
                    $0.mac = key; $0.ipv4 = ["192.168.1.32","192.168.1.116","192.168.1.129"][i]
                    $0.ipv6 = ["2001:db8::\(i + 10)"]; $0.expires = now + 6400
                    $0.lastSeen = now - Int64(i * 300)
                    $0.granted = i < 2; $0.seen4 = i < 2; $0.seen6 = i == 0; $0.advertised = i < 2
                }
            }
            state.traffic.running = true
            state.traffic.downloadBytes = 2_345_671_234; state.traffic.uploadBytes = 91_821_773
            state.traffic.tcpConnections = 12; state.traffic.udpConnections = 6
            state.traffic.groups = [HP_Group.with { $0.tag = "影音"; $0.type = "selector"; $0.candidates = ["东京","直连"]; $0.selected = "东京" }]
            for i in 0..<6 {
                let flow = HP_Flow.with {
                    $0.id = Int64(i+1); $0.source = state.devices[i%2].ipv4
                    $0.domain = ["video.example","photos.example","music.example"][i%3]
                    $0.destination = "203.0.113.\(i+1):443"; $0.network = i%3 == 0 ? "udp" : "tcp"
                    $0.outbound = i%2 == 0 ? "东京" : "直连"
                    if i%2 == 0 {
                        $0.trace.rule.kind = i == 0 ? "exception" : "device"
                        $0.trace.rule.mac = tv
                        if i == 0 {
                            $0.trace.rule.number = 1; $0.trace.rule.match = "domain_suffix"
                            $0.trace.rule.value = "video.example"
                        }
                        $0.trace.hops = [HP_RouteHop.with {
                            $0.tag = "影音"; $0.selected = "东京"; $0.reason = "manual"; $0.type = "selector"
                        }]
                        $0.trace.finalType = "socks"
                    } else {
                        $0.trace.rule.kind = "default"
                        $0.trace.finalType = "direct"
                    }
                    $0.active = i < 4; $0.startedAt = now - Int64(i*3)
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
}
#endif
