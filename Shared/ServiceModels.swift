import Foundation

struct DeviceRecord: Codable {
    var mac: String
    var hostname: String = ""
    var ipv4: String = ""
    var ipv6: [String]?
    var lastSeen: Int64 = 0
    var expires: Int64 = 0
    var granted: Bool = false
    var seen4: Bool = false
    var seen6: Bool = false
    var advertised: Bool = false

    func title(_ policy: Policy) -> String {
        if !policy.alias.isEmpty { return policy.alias }
        return hostname.isEmpty ? mac.uppercased() : hostname
    }
    func routeSummary(_ policy: Policy) -> String {
        if policy.managed != granted && !seen4 { return "等待重新连接" }
        if !policy.managed { return "主路由直连" }
        if !seen4 && !seen6 { return "已下发，等待流量" }
        return policy.outbound.isEmpty ? "跟随全局" : policy.outbound
    }
}

struct TrafficSnapshot: Decodable {
    struct Group: Decodable {
        let tag: String
        let type: String
        let candidates: [String]?
        let selected: String?
    }
    struct Source: Decodable {
        let source: String
        let uploadBytes, downloadBytes: Int64
        let tcpConnections, udpConnections: Int
    }
    var running = false
    var uploadBytes: Int64 = 0
    var downloadBytes: Int64 = 0
    var tcpConnections = 0
    var udpConnections = 0
    var currentNode: String?
    var groups: [Group]?
    var devices: [Source]?
    var lastError: String?
}

struct GatewayEvent: Codable {
    let time: Int64
    let level: String
    let category: String
    let message: String
}

struct Port: Decodable {
    let name: String
    let displayName: String?
    let kind: String?
    let ipv4: [String]?
    let up: Bool?
}

struct ServiceStatus: Decodable {
    var revision: Int64 = 0
    var running = false
    var ready = false
    var dhcpEnabled = false
    var dhcpReady = false
    var ipv6Ready = false
    var vmMAC = ""
    var fault = ""
    var devices: [DeviceRecord]?
    var events: [GatewayEvent]?
    var ports: [Port]?
    var traffic: TrafficSnapshot?
    var config: GatewaySettings?
}

struct ServiceRequest: Encodable {
    var op: String
    var revision: Int64?
    var config: GatewaySettings?
    var profile: String?
    var confirmed: Bool?
}

struct ServiceResponse: Decodable {
    var ok: Bool
    var error: String?
    var status: ServiceStatus?
    var localConfig: String?
}
