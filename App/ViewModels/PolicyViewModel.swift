import Foundation

/// A display-only projection. Neither the source document nor connection
/// settings, credentials and test URLs survive construction.
struct PolicyViewModel: Equatable {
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
    }

    let groups: [Group]
    let standalone: [Node]

    // Typed decoding deliberately ignores all fields except the topology.
    private struct Profile: Decodable {
        let outbounds: [Outbound]
    }
    private struct Outbound: Decodable {
        let tag: String
        let type: String
        let outbounds: [String]?
        let `default`: String?
        var isGroup: Bool { type == "selector" || type == "urltest" }
    }

    // Keep in sync with Gateway/internal/profile's allowed outbound types.
    private static let kinds: Set<String> = [
        "selector", "urltest", "direct", "block", "socks", "http", "shadowsocks", "snell",
        "vmess", "trojan", "naive", "ssh", "shadowtls", "vless", "anytls", "hysteria", "hysteria2", "tuic"
    ]

    private static func visibleTag(_ tag: String) -> Bool {
        !tag.isEmpty && tag.utf8.count <= 512 && !tag.contains("://") &&
        !(tag.contains("@") && tag.contains(":")) &&
        tag == tag.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !tag.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    init(profile: String, live: [HP_Group], selections: [String: String]) {
        guard profile.utf8.count <= 2_097_152,
              let document = try? JSONDecoder().decode(Profile.self, from: Data(profile.utf8)),
              document.outbounds.count <= 8192 else {
            self.init(groups: [], standalone: [])
            return
        }
        let items = document.outbounds.filter { Self.kinds.contains($0.type) && Self.visibleTag($0.tag) }
        var kinds: [String: String] = [:]
        for item in items {
            guard kinds.updateValue(item.type, forKey: item.tag) == nil else {
                self.init(groups: [], standalone: [])
                return
            }
        }
        let runtime = Dictionary(live.map { ($0.tag, $0) }, uniquingKeysWith: { first, _ in first })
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
            if let current = runtime[group.tag], current.type == group.type,
               seen.contains(current.selected),
               current.candidates.isEmpty || current.candidates.contains(current.selected) {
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
        let groups = definitions.map { group in
            let current = chosen[group.tag] ?? ""
            let nodes = (members[group.tag] ?? []).compactMap { tag -> Node? in
                guard let kind = kinds[tag] else { return nil }
                return Node(tag: tag, kind: kind, selected: tag == current, path: paths[tag] ?? [])
            }
            return Group(tag: group.tag, kind: group.type, current: current, path: paths[group.tag] ?? [], nodes: nodes)
        }
        let loose = items.compactMap { item -> Node? in
            guard !item.isGroup, !referenced.contains(item.tag) else { return nil }
            return Node(tag: item.tag, kind: item.type, selected: false, path: [])
        }
        self.init(groups: groups, standalone: loose)
    }

    private init(groups: [Group], standalone: [Node]) {
        self.groups = groups
        self.standalone = standalone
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
            return Group(tag: group.tag, kind: group.kind, current: group.current, path: group.path, nodes: nodes)
        }
        return PolicyViewModel(groups: visible, standalone: standalone.filter { matches($0.tag, $0.kind) })
    }
}
