import Foundation
import Network

/// Only project the fields this editor understands. In particular never retain
/// the profile, HTTP headers, authentication options or unknown server data.
struct DNSSettingsViewModel: Equatable {
    enum Mode { case profile, custom }
    enum Kind: String, CaseIterable {
        case udp, tcp, https, tls, quic, h3, hosts, fakeip, tailscale, other
    }
    struct Server: Equatable {
        var tag: String
        var kind: Kind
        var address = ""
        var detour: String?
        var editable: Bool { kind != .other && kind != .fakeip && kind != .tailscale }
    }
    struct Mapping: Equatable {
        var domain: String
        var addresses: [String]
        // sing-box compares rule entries to lowercased DNS names without the root dot.
        fileprivate var ruleDomain: String {
            (domain.hasSuffix(".") ? domain.dropLast() : domain[...]).lowercased()
        }
        // sing-box predefined maps have no per-entry switches or annotations.
        var enabled: Bool? { nil }
        var comment: String? { nil }
    }

    static let defaultDescription = "未配置 DNS 时，网关使用独立 DNS 地址作为默认 UDP 服务器，并用它解析节点域名。应用管理路由时默认启用反向映射。"
    var mode: Mode = .profile {
        didSet {
            if mode == .profile { servers = []; final = nil; hosts = [] }
        }
    }
    var servers: [Server] = []
    var final: String?
    var hosts: [Mapping] = []
    private(set) var reason: String?
    var editable: Bool { reason == nil }

    static func newHostsServer() -> Server { Server(tag: "hosts", kind: .hosts) }

    static func newHostsServer(existing: [Server]) -> Server {
        var server = newHostsServer()
        let tags = Set(existing.map(\.tag))
        if tags.contains(server.tag) { server.tag = unusedTag(prefix: server.tag, tags: tags) }
        return server
    }

    static func newServerTag(existing: [String]) -> String {
        unusedTag(prefix: "dns", tags: Set(existing))
    }

    private static func unusedTag(prefix: String, tags: Set<String>) -> String {
        var index = 1
        while tags.contains("\(prefix)-\(index)") { index += 1 }
        return "\(prefix)-\(index)"
    }

    private typealias Object = [String: Any]
    private static let unsupported = "DNS 包含此窗口无法保留的选项，请在「编辑配置」中修改。"
    private static let malformed = "配置格式无效，请先在「编辑配置」中检查 JSON。"

    init(profile: String) {
        self.init(parsed: try? ProfileSource(profile))
    }

    private init(parsed: ProfileSource?) {
        guard let parsed, let root = try? JSONSerialization.jsonObject(with: Data(parsed.json.utf8)) as? Object else {
            reason = Self.malformed
            return
        }
        guard let value = root["dns"] else { return }
        mode = .custom
        guard let dns = value as? Object, let items = (dns["servers"] ?? []) as? [Object] else {
            reason = Self.unsupported
            return
        }
        final = dns["final"] as? String
        if !Set(dns.keys).isSubset(of: ["servers", "final", "rules"]) || (dns["final"] != nil && final == nil) {
            reason = Self.unsupported
        }
        var sawHosts = false
        for (index, item) in items.enumerated() {
            let kind = Kind(rawValue: item["type"] as? String ?? "") ?? .other
            let tag = item["tag"] as? String ?? String(index)
            var server = Server(tag: tag, kind: kind)
            if item["tag"] != nil && !(item["tag"] is String) { reason = Self.unsupported }
            switch kind {
            case .hosts:
                guard !sawHosts else {
                    reason = "多个 Hosts 服务器需要分别管理，请在「编辑配置」中修改。"
                    servers.append(server)
                    continue
                }
                sawHosts = true
                if !Set(item.keys).isSubset(of: ["type", "tag", "predefined"]) { reason = Self.unsupported }
                if let table = item["predefined"] as? Object {
                    for field in parsed.fields where field.path.count == 5 && field.path[0] == "dns" &&
                        field.path[1] == "servers" && field.path[2] == String(index) && field.path[3] == "predefined" {
                        let domain = field.path[4]
                        if let list = table[domain] as? [String] {
                            hosts.append(Mapping(domain: domain, addresses: list))
                        } else if let address = table[domain] as? String {
                            hosts.append(Mapping(domain: domain, addresses: [address]))
                        } else { reason = Self.unsupported }
                    }
                } else if item["predefined"] != nil { reason = Self.unsupported }
            case .fakeip, .tailscale, .other:
                // These have dedicated ranges, endpoint references or an unknown schema.
                reason = "FakeIP、Tailscale 或其他特殊 DNS 服务器请在「编辑配置」中修改。"
            default:
                server.address = item["server"] as? String ?? ""
                server.detour = item["detour"] as? String
                if !Set(item.keys).isSubset(of: ["type", "tag", "server", "detour"]) ||
                    (item["server"] != nil && !(item["server"] is String)) ||
                    (item["detour"] != nil && server.detour == nil) { reason = Self.unsupported }
            }
            servers.append(server)
        }
        if let rules = dns["rules"] {
            // Only this complete, exact-domain rule can be reconstructed by the sheet.
            guard let rules = rules as? [Object], rules.count == 1, rules[0].count == 2,
                  let tag = servers.first(where: { $0.kind == .hosts })?.tag,
                  rules[0]["server"] as? String == tag,
                  let domains = rules[0]["domain"] as? [String], !hosts.isEmpty,
                  domains.count == hosts.count, Set(domains) == Set(hosts.map(\.ruleDomain)) else {
                reason = Self.unsupported
                return
            }
        }
    }

    // Resolve derived fields once for validation and serialization. Keep the
    // editable draft independent of automatic tags and the default selection.
    private var resolved: Self {
        guard mode == .custom else { return self }
        var result = self
        if let server = servers.first(where: { $0.kind == .hosts }) {
            if hosts.isEmpty {
                result.servers.removeAll { $0.kind == .hosts }
                if final == server.tag { result.final = nil }
            }
        } else if !hosts.isEmpty {
            result.servers.append(Self.newHostsServer(existing: servers))
        }
        if result.final == nil {
            result.final = result.servers.first { $0.kind != .hosts }?.tag
        }
        return result
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.resolved.matches(rhs.resolved)
    }

    private func matches(_ other: Self) -> Bool {
        mode == other.mode && reason == other.reason && servers == other.servers &&
            final == other.final && hosts == other.hosts
    }

    var validationMessage: String? { resolved.validate() }

    private func validate() -> String? {
        if let reason { return reason }
        if mode == .profile {
            return servers.isEmpty && hosts.isEmpty && final == nil ? nil : "使用默认 DNS 时请移除自定义设置。"
        }
        var names = Set<String>()
        var hasHosts = false
        for server in servers {
            guard Self.validTag(server.tag), names.insert(server.tag).inserted else { return "DNS 服务器名称无效或重复。" }
            if server.kind == .fakeip && final == server.tag { return "默认 DNS 服务器不能使用 FakeIP。" }
            guard server.editable else { return Self.unsupported }
            if server.kind == .hosts {
                guard !hasHosts, server.address.isEmpty, server.detour == nil else {
                    return "只能使用一个内嵌 Hosts 服务器，不能设置地址或上游出口。"
                }
                hasHosts = true
            } else {
                guard Self.validUpstream(server.address) else { return "DNS 地址无效，请填写可用的 IP 地址或域名。" }
                if let detour = server.detour, !Self.validTag(detour) { return "连接引用的上游出口无效。" }
            }
        }
        if let final, !names.contains(final) { return "默认 DNS 服务器不存在。" }
        var domains = Set<String>()
        for mapping in hosts {
            if mapping.domain.contains("*") { return "Hosts 不支持通配符，请填写完整域名。" }
            guard Self.validDomain(mapping.domain), domains.insert(mapping.ruleDomain).inserted else {
                return "Hosts 域名无效或重复。"
            }
            guard !mapping.addresses.isEmpty, mapping.addresses.allSatisfy({ address in
                !address.contains("%") && !address.contains("\0") && (IPv4Address(address) != nil || IPv6Address(address) != nil)
            }) else { return "Hosts 需要非空的域名和 IP 地址映射。" }
        }
        return nil
    }

    private static func validTag(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 512 && text == text.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !text.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    private static func validDomain(_ text: String) -> Bool {
        let host = text.hasSuffix(".") ? text.dropLast() : text[...]
        guard !host.isEmpty, host.utf8.count <= 253, host.contains(where: { $0.isLetter }),
              host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            (1...63).contains($0.utf8.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
        }
    }

    private static func validUpstream(_ text: String) -> Bool {
        guard !text.contains("\0"), !text.contains("%") else { return false }
        if let ip = DevicesViewModel.routedKey(text) {
            return ip.count != 16 || !ip.starts(with: [0,0,0,0,0,0,0,0,0,0,255,255])
        }
        let host = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host != "localhost" && !host.hasSuffix(".localhost") && validDomain(text)
    }

    func applying(to source: String) throws -> String {
        let draft = resolved
        if let problem = draft.validate() { throw Validation.message(problem) }
        let parsed = try ProfileSource(source)
        let current = Self(parsed: parsed)
        if let reason = current.reason { throw Validation.message(reason) }
        if draft.servers.contains(where: { $0.detour != nil }) {
            let tags = Set(try ProfileReview(source).tags)
            if draft.servers.contains(where: { $0.detour.map { !tags.contains($0) } ?? false }) {
                throw Validation.message("连接引用的上游出口不存在。")
            }
        }
        // Older profiles may have mappings with no routing rule. Saving one
        // must install that rule even when no mapping was edited.
        if current.matches(draft), hosts.isEmpty || parsed.fields.contains(where: { $0.path == ["dns", "rules"] }) {
            return source
        }
        let fields = parsed.fields.filter { $0.path.count == 1 }
        let field = fields.first { $0.path == ["dns"] }
        let text = NSMutableString(string: source)
        if mode == .profile {
            guard let field else { return source }
            // Remove punctuation separately so comments between members survive.
            if let comma = field.comma { text.deleteCharacters(in: NSRange(location: comma, length: 1)) }
            text.deleteCharacters(in: field.range)
            if field.comma == nil, let comma = fields.dropLast().last?.comma {
                text.deleteCharacters(in: NSRange(location: comma, length: 1))
            }
            return text as String
        }
        let newline = source.contains("\r\n") ? "\r\n" : "\n"
        var indent = "  "
        if let offset = (field ?? fields.first)?.range.location {
            let line = text.lineRange(for: NSRange(location: offset, length: 0)).location
            let prefix = text.substring(with: NSRange(location: line, length: offset - line))
            if prefix.allSatisfy({ $0 == " " || $0 == "\t" }) { indent = prefix }
        }
        let block = try draft.formatted(indent: indent, newline: newline)
        if let field {
            text.replaceCharacters(in: NSRange(location: field.valueStart, length: NSMaxRange(field.range) - field.valueStart), with: block)
        } else {
            let start = (parsed.json as NSString).range(of: "{").location + 1
            let suffix = fields.isEmpty ? newline : ","
            text.insert(newline + indent + "\"dns\": " + block + suffix, at: start)
        }
        let output = text as String
        guard output.utf8.count <= 2_097_152 else { throw Validation.message("配置不能超过 2 MB。") }
        return output
    }

    // Preserve server and mapping order. JSONEncoder handles escaping for all
    // user strings, including domain keys and quoted or non-ASCII tags.
    private func formatted(indent: String, newline: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func quoted(_ value: String) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        func collection(_ values: [String], depth: Int, array: Bool = false) -> String {
            let (open, close) = array ? ("[", "]") : ("{", "}")
            if values.isEmpty { return open + close }
            let base = newline + indent + String(repeating: "  ", count: depth)
            return open + base + "  " + values.joined(separator: "," + base + "  ") + base + close
        }
        let list = try servers.map { server in
            var fields = ["\"type\": \"\(server.kind.rawValue)\"", "\"tag\": \(try quoted(server.tag))"]
            if server.kind == .hosts {
                let table = try hosts.map { mapping in
                    let addresses = try mapping.addresses.map(quoted)
                    return try quoted(mapping.domain) + ": " + collection(addresses, depth: 4, array: true)
                }
                fields.append("\"predefined\": " + collection(table, depth: 3))
            } else {
                fields.append("\"server\": " + (try quoted(server.address)))
                if let detour = server.detour { fields.append("\"detour\": " + (try quoted(detour))) }
            }
            return collection(fields, depth: 2)
        }
        var fields = ["\"servers\": " + collection(list, depth: 1, array: true)]
        if let server = servers.first(where: { $0.kind == .hosts }) {
            let domains = try hosts.map { try quoted($0.ruleDomain) }
            let rule = try collection(["\"domain\": " + collection(domains, depth: 3, array: true),
                                       "\"server\": " + quoted(server.tag)], depth: 2)
            fields.append("\"rules\": " + collection([rule], depth: 1, array: true))
        }
        if let final { fields.append("\"final\": " + (try quoted(final))) }
        return collection(fields, depth: 0)
    }
}
