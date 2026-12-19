import Foundation

enum Validation: Error, LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case let .message(value): return value }
    }
}

struct GatewaySettings: Codable, Equatable {
    var port = ""
    var host = ""
    var prefix = 24
    var router = ""
    var vm = ""
    var dns = ""
    var first = ""
    var last = ""
    var excluded: [String] = []
    var leaseHours = 12
    var ipv6 = true
    var devices: [String: Policy] = [:]
    var rules: [RoutingRule] = []
    var selections: [String: String] = [:]

    var networkKey: String { [port, host, String(prefix), router, vm].joined(separator: "/") }
    func validated() throws -> GatewaySettings {
        guard !port.isEmpty, (8...29).contains(prefix) else {
            throw Validation.message("请指定有线网口和正确的子网前缀。")
        }
        let value = try IPv4(host).value
        let mask = UInt32.max << (32 - prefix)
        let network = value & mask
        let broadcast = network | ~mask
        func member(_ text: String) throws -> UInt32 {
            let ip = try IPv4(text).value
            guard IPv4.usable(ip), ip > network, ip < broadcast else {
                throw Validation.message("\(text) 不能用作所选家庭网段内的设备地址。")
            }
            return ip
        }
        let reserved = try [member(host), member(router), member(vm)]
        guard Set(reserved).count == 3 else { throw Validation.message("Mac、主路由器和 VM 网关应使用三个不同地址。") }
        let resolver = try IPv4(dns).value
        guard resolver != value, resolver != reserved[2], IPv4.usable(resolver), resolver != network, resolver != broadcast else {
            throw Validation.message("未接管设备的 DNS 不能依赖 Mac 或 VM 网关。")
        }
        let start = try member(first), end = try member(last)
        guard start <= end, end - start < 4096 else { throw Validation.message("地址范围不正确，单次最多管理 4096 个地址。") }
        guard (1...168).contains(leaseHours) else { throw Validation.message("地址有效期为 1 至 168 小时。") }
        var unavailable = Set(reserved + [resolver])
        for item in excluded { unavailable.insert(try member(item)) }
        for (mac, info) in devices {
            guard HardwareAddress.canonical(mac) == mac else { throw Validation.message("设备地址不正确。") }
            if !info.fixed.isEmpty {
                let fixed = try member(info.fixed)
                guard unavailable.insert(fixed).inserted else { throw Validation.message("固定地址 \(info.fixed) 已被占用。") }
            }
        }
        guard (start...end).contains(where: { !unavailable.contains($0) }) else {
            throw Validation.message("范围内没有可分配的地址。")
        }
        return self
    }
}

struct Policy: Codable, Equatable {
    var alias = ""
    var icon = "desktopcomputer"
    var fixed = ""
    var managed = false
    var outbound = ""
}

struct RoutingRule: Codable, Equatable {
    var mac = ""
    var kind = "domain_suffix"
    var value = ""
    var outbound = ""
}

struct IPv4: Hashable {
    let value: UInt32
    init(_ text: String) throws {
        let fields = text.split(separator: ".", omittingEmptySubsequences: false)
        let octets = fields.compactMap { part -> UInt8? in
            guard let n = UInt8(part), String(n) == part else { return nil }
            return n
        }
        guard octets.count == 4, fields.count == 4 else { throw Validation.message("请检查 IPv4 地址「\(text)」。") }
        value = octets.reduce(0) { ($0 << 8) | UInt32($1) }
    }
    static func usable(_ ip: UInt32) -> Bool {
        ip >> 24 != 0 && ip >> 24 != 127 && ip >> 16 != 0xa9fe && ip < 0xe0000000
    }
    static func string(_ v: UInt32) -> String {
        [24, 16, 8, 0].map { String((v >> $0) & 255) }.joined(separator: ".")
    }
}

enum HardwareAddress {
    static func canonical(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digits: String
        if let joiner = text.first(where: { ":-.".contains($0) }) {
            let chunks = text.split(separator: joiner, omittingEmptySubsequences: false)
            let width = joiner == "." ? 4 : 2
            guard chunks.count * width == 12, chunks.allSatisfy({ $0.count == width }) else { return nil }
            digits = chunks.joined()
        } else { digits = text }
        guard digits.utf8.count == 12, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              digits != "000000000000", let first = UInt8(digits.prefix(2), radix: 16), first & 1 == 0 else { return nil }
        return stride(from: 0, to: 12, by: 2).map { String(digits.dropFirst($0).prefix(2)) }.joined(separator: ":")
    }
    static func locallyAdministered(_ canonical: String) -> Bool {
        (UInt8(canonical.prefix(2), radix: 16) ?? 0) & 2 != 0
    }
}

struct VendorIndex {
    private var entries: [String: String] = [:]
    init(_ data: String) {
        for row in data.split(separator: "\n") {
            let pieces = row.split(separator: "\t", maxSplits: 1)
            if pieces.count == 2 { entries[String(pieces[0])] = String(pieces[1]) }
        }
    }
    func vendor(_ mac: String) -> String {
        guard let address = HardwareAddress.canonical(mac) else { return "未知设备" }
        if HardwareAddress.locallyAdministered(address) { return "可能为私有地址" }
        let hex = address.replacingOccurrences(of: ":", with: "")
        for length in [9, 7, 6] {
            if let vendor = entries[String(hex.prefix(length))] { return vendor }
        }
        return "厂商未知"
    }
}

struct ProxyProfile {
    static let direct = """
    {
      "dns": {"servers": [{"type":"udp","tag":"upstream","server":"1.1.1.1"}]},
      "outbounds": [{"type":"direct","tag":"direct"}],
      "route": {"final":"direct"}
    }
    """
    let json: String
    let tags: [String]

    init(_ source: String) throws {
        guard source.utf8.count <= 2_097_152, let value = try JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any],
              let outputs = value["outbounds"] as? [[String: Any]], !outputs.isEmpty else {
            throw Validation.message("请选择包含 outbounds 的 sing-box JSON 配置，大小不超过 2 MB。")
        }
        tags = try outputs.map { item in
            guard let tag = item["tag"] as? String, !tag.isEmpty, item["type"] is String else {
                throw Validation.message("每个出口必须提供 type 和唯一的 tag。")
            }
            return tag
        }
        guard Set(tags).count == tags.count else { throw Validation.message("节点名称重复。") }
        json = source
    }
    func prepared(removingInbounds consent: Bool) throws -> (text: String, removed: Bool) {
        guard var doc = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let items = doc["inbounds"] as? [Any], !items.isEmpty else { return (json, false) }
        guard consent else { throw Validation.message("新订阅包含网络入口，请先预览并确认。") }
        doc.removeValue(forKey: "inbounds")
        let clean = try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return (String(decoding: clean, as: UTF8.self), true)
    }
    func validateReferences(_ settings: GatewaySettings) throws {
        let used = settings.devices.values.map(\.outbound) + settings.rules.map(\.outbound) +
            Array(settings.selections.keys) + Array(settings.selections.values)
        if let missing = used.first(where: { !$0.isEmpty && !tags.contains($0) }) {
            throw Validation.message("新配置缺少正在使用的「\(missing)」。已保留上次配置。")
        }
    }
}
