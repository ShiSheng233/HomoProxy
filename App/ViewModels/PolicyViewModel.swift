import Foundation

/// A display-only projection. Neither the source document nor connection
/// settings, credentials and test URLs survive construction.
struct PolicyViewModel: Equatable {
    enum Source: Equatable {
        case saved
        /// An empty list while running means unavailable, not stopped.
        case live([HP_Group])
    }

    struct Node: Equatable {
        let tag: String
        let kind: String
        let selected: Bool
        let path: [String]
    }

    struct Group: Equatable {
        let tag: String
        let kind: String
        let current: String
        let path: [String]
        let nodes: [Node]
        let canSelect: Bool
        let canReset: Bool
    }

    let groups: [Group]
    let standalone: [Node]

    var manualGroups: [HP_Group] {
        groups.compactMap { group in
            guard group.canSelect else { return nil }
            var item = HP_Group()
            item.tag = group.tag
            item.type = group.kind
            item.candidates = group.nodes.map(\.tag)
            item.selected = group.current
            return item
        }
    }

    // Typed decoding deliberately ignores all fields except the topology.
    private struct Profile: Decodable {
        struct Route: Decodable { let final: String? }
        let route: Route?
        let outbounds: [Outbound]?
        let endpoints: [Outbound]?
    }
    private struct Outbound: Decodable {
        let tag: String
        let type: String
        let outbounds: [String]?
        let `default`: String?
        var isGroup: Bool { type == "selector" || type == "urltest" }

        private enum Keys: String, CodingKey { case tag, type, outbounds, `default` }

        init(from decoder: Decoder) throws {
            let entry = try decoder.container(keyedBy: Keys.self)
            let name = try entry.decodeIfPresent(String.self, forKey: .tag) ?? ""
            // sing-box numbers anonymous entries within each source array
            // before resolving both lists in the same namespace.
            tag = name.isEmpty ? String(decoder.codingPath.last?.intValue ?? 0) : name
            type = try entry.decode(String.self, forKey: .type)
            outbounds = try entry.decodeIfPresent([String].self, forKey: .outbounds)
            `default` = try entry.decodeIfPresent(String.self, forKey: .default)
        }
    }

    // Keep in sync with Gateway/internal/profile's allowed outbound types.
    private static let kinds: Set<String> = [
        "selector", "urltest", "direct", "block", "socks", "http", "shadowsocks", "snell",
        "vmess", "trojan", "naive", "ssh", "shadowtls", "vless", "anytls", "hysteria", "hysteria2", "tuic"
    ]

    static func visibleTag(_ tag: String) -> Bool {
        !tag.isEmpty && tag.utf8.count <= 512 && !tag.contains("://") &&
        !(tag.contains("@") && tag.contains(":")) &&
        tag == tag.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !tag.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    // Validate the entire dependency path before allowing a saved choice.
    // Walk leaves first so cycles and invalid child groups stay read-only
    // without recursively following an untrusted subscription.
    private static func validGroups(_ groups: [Outbound], members: [String: [String]]) -> Set<String> {
        var unresolved: [String: Int] = [:]
        var parents: [String: [String]] = [:]
        var ready: [String] = []
        for group in groups {
            guard let names = members[group.tag], !names.isEmpty, names.count == group.outbounds?.count,
                  group.default.map({ names.contains($0) }) ?? true else { continue }
            let nested = names.filter { members[$0] != nil }
            if nested.isEmpty { ready.append(group.tag) }
            unresolved[group.tag] = nested.count
            for tag in nested { parents[tag, default: []].append(group.tag) }
        }
        var valid = Set<String>()
        while let tag = ready.popLast() {
            valid.insert(tag)
            for parent in parents[tag] ?? [] {
                unresolved[parent, default: 0] -= 1
                if unresolved[parent] == 0 { ready.append(parent) }
            }
        }
        return valid
    }

    init(profile: String, source: Source, selections: [String: String]) {
        guard let json = try? ProfileSource(profile).json,
              let document = try? JSONDecoder().decode(Profile.self, from: Data(json.utf8)),
              (document.outbounds?.count ?? 0) + (document.endpoints?.count ?? 0) <= 8192 else {
            self.init(groups: [], standalone: [])
            return
        }
        let outputs = (document.outbounds ?? []).filter { Self.kinds.contains($0.type) }
        let endpoints = (document.endpoints ?? []).filter { $0.type == "wireguard" || $0.type == "tailscale" }
        let items = (outputs + endpoints).filter { Self.visibleTag($0.tag) }
        var kinds: [String: String] = [:]
        for item in items {
            guard kinds.updateValue(item.type, forKey: item.tag) == nil else {
                self.init(groups: [], standalone: [])
                return
            }
        }
        let runtime: [String: [HP_Group]]?
        switch source {
        case .saved: runtime = nil
        case .live(let groups): runtime = Dictionary(grouping: groups, by: \.tag)
        }
        let definitions = items.filter(\.isGroup)
        var members: [String: [String]] = [:]
        var chosen: [String: String] = [:]
        var referenced = Set<String>()
        for group in definitions {
            var seen = Set<String>()
            let candidates = (group.outbounds ?? []).filter {
                $0 != group.tag && kinds[$0] != nil && seen.insert($0).inserted
            }
            members[group.tag] = candidates
            referenced.formUnion(candidates)
            if let runtime {
                // A reused tag or a stale superset must not authorize a node
                // that no longer belongs to this group. Order may differ.
                guard let reports = runtime[group.tag], reports.count == 1, let current = reports.first,
                      current.type == group.type, seen.contains(current.selected),
                      current.candidates.count == candidates.count, Set(current.candidates) == seen else { continue }
                chosen[group.tag] = current.selected
            } else if group.type == "selector" {
                // sing-box selects the first declared member only when no
                // default was specified. A missing tag is not a replacement.
                if let manual = selections[group.tag], seen.contains(manual) {
                    chosen[group.tag] = manual
                } else if let fallback = group.default ?? group.outbounds?.first, seen.contains(fallback) {
                    chosen[group.tag] = fallback
                }
            }
            // An automatic test group has no known winner until reported.
        }

        // A malicious chain can be as long as the complete outbound array.
        // Follow only known choices, without recursion or quadratic storage.
        var paths: [String: [String]] = [:]
        for group in definitions {
            var visited: Set<String> = [group.tag]
            var cursor = group.tag
            var path: [String] = []
            while path.count < 64, let next = chosen[cursor], visited.insert(next).inserted {
                path.append(next)
                cursor = next
            }
            paths[group.tag] = path
        }
        let valid = Self.validGroups(definitions, members: members)
        let groups = definitions.map { group in
            let current = chosen[group.tag] ?? ""
            let nodes = (members[group.tag] ?? []).compactMap { tag -> Node? in
                guard let kind = kinds[tag] else { return nil }
                return Node(tag: tag, kind: kind, selected: tag == current, path: paths[tag] ?? [])
            }
            let canSelect = group.type == "selector" && valid.contains(group.tag) && !current.isEmpty
            return Group(tag: group.tag, kind: group.type, current: current, path: paths[group.tag] ?? [],
                         nodes: nodes, canSelect: canSelect, canReset: canSelect && selections[group.tag] != nil)
        }
        var loose = items.compactMap { item -> Node? in
            guard !item.isGroup, !referenced.contains(item.tag) else { return nil }
            return Node(tag: item.tag, kind: item.type, selected: false, path: [])
        }
        if document.outbounds?.isEmpty != false, kinds["direct"] == nil,
           (document.route?.final ?? "").isEmpty || document.route?.final == "direct" {
            loose.append(Node(tag: "direct", kind: "direct", selected: false, path: []))
        }
        self.init(groups: groups, standalone: loose)
    }

    private init(groups: [Group], standalone: [Node]) {
        self.groups = groups
        self.standalone = standalone
    }

    /// The authorization link can include a one-time secret. Neither a card
    /// nor a confirmation panel needs anything beyond the HTTPS host.
    static func loginHost(_ url: URL?, preview: Bool) -> String? {
        guard !preview, let url, url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, let host = url.host, !host.isEmpty,
              !host.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.properties.generalCategory == .control })
        else { return nil }
        return host
    }

    static func loginStillPending(_ pending: URL, current: URL?, preview: Bool) -> Bool {
        loginHost(current, preview: preview) != nil && pending.absoluteString == current?.absoluteString
    }

    static func tailscaleState(_ state: String) -> String {
        switch state {
        case "Running": "已连接"
        case "Starting": "正在连接"
        case "Stopped": "已停止"
        case "NeedsLogin": "等待登录"
        case "NeedsMachineAuth": "等待设备批准"
        case "InUseOtherUser": "其他用户正在使用"
        default: "状态未知"
        }
    }

    static func latency(_ microseconds: Int64) -> String? {
        guard microseconds > 0 else { return nil }
        // Keep sub-millisecond observations distinct from a missing probe.
        var number = String(format: microseconds < 1000 ? "%.3f" : "%.1f",
                            locale: Locale(identifier: "en_US_POSIX"), Double(microseconds) / 1000)
        while number.last == "0" { number.removeLast() }
        if number.last == "." { number.removeLast() }
        return number + " ms"
    }

    static func preferredDERP(_ network: HP_TailscaleNetwork) -> String? {
        preferredDERP(network) { code, delay in
            delay.map { code + "  " + $0 } ?? code
        }
    }

    static func preferredDERP<T>(_ network: HP_TailscaleNetwork, format: (String, String?) -> T) -> T? {
        let code = network.homeDerp.uppercased()
        guard !code.isEmpty else { return nil }
        guard network.state == "Running", network.hasReport, network.report.checkedAt > 0,
              let match = network.report.regions.first(where: { $0.code.uppercased() == code }) else {
            return format(code, nil)
        }
        return format(code, latency(match.latencyUs))
    }

    // A preferred DERP location does not describe an active peer path.
    static func peerPath(_ peer: HP_TailscalePeer, connected: Bool) -> String? {
        guard connected, peer.online else { return nil }
        guard peer.active else { return "路径待确认" }
        switch peer.path {
        case "direct": return "直连"
        case "peer-relay": return "Peer Relay"
        case "derp": return peer.derp.isEmpty ? "经 DERP" : "经 DERP  " + peer.derp.uppercased()
        default: return "路径待确认"
        }
    }

    /// Search is a projection of the same decisions. Filtering the selected
    /// node out of a group must never switch the selection to a visible one.
    func filtered(_ query: String) -> PolicyViewModel {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty { return self }
        func matches(_ name: String, _ kind: String) -> Bool {
            let label: String
            switch kind {
            case "selector": label = "手动选择"
            case "urltest": label = "自动选择"
            case "direct": label = "直连"
            case "block": label = "拦截"
            default: label = ""
            }
            return name.localizedStandardContains(term) || kind.localizedStandardContains(term) || label.contains(term)
        }
        let visible = groups.compactMap { group -> Group? in
            if matches(group.tag, group.kind) { return group }
            let nodes = group.nodes.filter { matches($0.tag, $0.kind) }
            if nodes.isEmpty { return nil }
            return Group(tag: group.tag, kind: group.kind, current: group.current, path: group.path, nodes: nodes,
                         canSelect: group.canSelect, canReset: group.canReset)
        }
        return PolicyViewModel(groups: visible, standalone: standalone.filter { matches($0.tag, $0.kind) })
    }
}
