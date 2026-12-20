import Foundation

/// Always format the immutable decision from the original connection.
/// A current policy, IP lease or group selection cannot explain past traffic.
struct TraceViewModel {
    struct Step: Equatable {
        let name: String
        let selected: String
        let reason: String
    }
    let flow: HP_Flow
    let rule: String
    let condition: String?
    let steps: [Step]
    let final: String
    let location: String?
    let scope: String?

    init(_ flow: HP_Flow) {
        self.flow = flow
        let trace = flow.trace
        let origin = trace.rule
        let number = origin.number > 0 ? " #\(origin.number)" : ""
        var source: String?
        switch origin.kind {
        case "exception":
            rule = "例外规则" + number
            if origin.mac == "local" { source = "本机" }
            else if origin.mac.isEmpty { source = "全局" }
            else { source = origin.mac.uppercased() }
        case "profile": rule = "配置规则" + number
        case "device":
            rule = "设备策略"
            if !origin.mac.isEmpty { source = origin.mac.uppercased() }
        case "builtin": rule = "内置规则"
        case "default": rule = "默认出口"
        default: rule = "未记录"
        }
        scope = source
        let fields = [
            "domain":"完整域名", "domain_suffix":"域名后缀", "ip_cidr":"IP 网段",
            "source_ip_cidr":"来源网段", "source_mac_address":"设备地址",
            "port":"端口", "network":"网络类型", "protocol":"协议",
            "rule_set":"规则集", "logical":"逻辑规则", "complex":"组合条件",
            "ip_version":"IP 版本", "ip_is_private":"私有地址", "source_ip_is_private":"私有来源地址",
            "hijack-dns":"DNS 请求", "sniff":"识别协议"
        ]
        if let name = fields[origin.match] {
            condition = origin.value.isEmpty ? name : name + "  " + origin.value
        } else { condition = nil }
        if origin.kind == "profile" && origin.number > 0 {
            location = "route.rules[\(origin.number - 1)]"
        } else { location = nil }

        steps = trace.hops.map { hop in
            let reason: String
            switch hop.reason {
            case "manual": reason = "手动选择"
            case "urltest": reason = "自动选择"
            case "default": reason = "默认选择"
            default: reason = "选择原因未知"
            }
            return Step(name: hop.tag.isEmpty ? "策略组" : hop.tag,
                        selected: hop.selected.isEmpty ? "未记录" : hop.selected, reason: reason)
        }
        final = Self.finalOutbound(flow)
    }

    static func finalOutbound(_ flow: HP_Flow) -> String {
        if flow.trace.finalType == "direct" {
            return ["","direct","直连"].contains(flow.outbound) ? "直连" : "\(flow.outbound)（直连）"
        }
        return flow.outbound.isEmpty ? "未记录" : flow.outbound
    }

    var searchKeys: [String] {
        [flow.source,flow.destination,flow.domain,rule,final,scope ?? "",condition ?? ""] +
        steps.flatMap { [$0.name,$0.selected,$0.reason] }
    }
    var summary: String {
        var lines = [flow.domain.isEmpty ? flow.destination : flow.domain, rule]
        if let location { lines.append(location) }
        if let scope { lines.append(scope) }
        if let condition { lines.append(condition) }
        lines += steps.map { "\($0.name) → \($0.selected)（\($0.reason)）" }
        lines.append("最终出口  \(final)")
        return lines.joined(separator:"\n")
    }
}
