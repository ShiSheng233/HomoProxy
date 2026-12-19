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

