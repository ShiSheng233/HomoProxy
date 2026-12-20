import Darwin
import Foundation
import SwiftProtobuf

struct DeviceActivity: Equatable {
    let connections: Int
    let download: Int64
    let upload: Int64
    let topHosts: [InsightsViewModel.Share]
}

struct ConnectionSummary: Equatable {
    let count: Int
    let active: Int
    let download: Int64
    let upload: Int64
    let outbounds: [InsightsViewModel.Share]
    let hosts: [InsightsViewModel.Share]
}

struct ConnectionsViewModel {
    enum Scope { case gateway, local }

    enum SortKey: String, CaseIterable {
        case source, target, rule, outbound, network, download, upload, state

        var title: String {
            switch self {
            case .source: return "来源"
            case .target: return "目标"
            case .rule: return "命中规则"
            case .outbound: return "出口"
            case .network: return "类型"
            case .download: return "下载"
            case .upload: return "上传"
            case .state: return "状态"
            }
        }
    }

    static func key(forColumn title: String) -> SortKey? {
        SortKey.allCases.first { $0.title == title }
    }

    struct Row: Equatable {
        let flow: HP_Flow
        var id: String {
            // Encode just the selection fields, including the full historical decision.
            let identity = HP_Flow.with {
                $0.id = flow.id
                $0.startedAt = flow.startedAt
                $0.source = flow.source
                $0.destination = flow.destination
                $0.trace = flow.trace
            }
            return identity.textFormatString()
        }
        var source: String { flow.source }
        var target: String { flow.domain.isEmpty ? flow.destination : flow.domain }
        let rule: String
        let outbound: String
        let network: String
        var download: String { Self.formatBytes(flow.downloadBytes) }
        var upload: String { Self.formatBytes(flow.uploadBytes) }
        var active: Bool { flow.active }
        let summary: String

        fileprivate init(_ trace: TraceViewModel) {
            flow = trace.flow
            rule = trace.rule
            outbound = trace.final
            network = flow.network.uppercased()
            summary = trace.summary
        }

        private static func formatBytes(_ bytes: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }

        fileprivate func precedes(_ other: Row, by key: SortKey) -> Bool {
            switch key {
            case .source: return source.localizedStandardCompare(other.source) == .orderedAscending
            case .target: return target.localizedStandardCompare(other.target) == .orderedAscending
            case .rule: return rule.localizedStandardCompare(other.rule) == .orderedAscending
            case .outbound: return outbound.localizedStandardCompare(other.outbound) == .orderedAscending
            case .network: return network.localizedStandardCompare(other.network) == .orderedAscending
            case .download: return flow.downloadBytes < other.flow.downloadBytes
            case .upload: return flow.uploadBytes < other.flow.uploadBytes
            case .state: return active && !other.active
            }
        }
    }

    struct Chip: Equatable {
        let name: String
        let count: Int
    }

    struct DeviceFilter: Equatable {
        let title: String
        let addresses: Set<String>

        init(title: String, addresses: Set<String>) {
            self.title = title
            self.addresses = Set(addresses.lazy.compactMap(Self.normalized))
        }

        fileprivate static func normalized(_ address: String) -> String? {
            guard let key = DevicesViewModel.routedKey(address) else { return nil }
            if key.count == 4 { return address }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            return key.withUnsafeBytes { bytes in
                guard inet_ntop(AF_INET6, bytes.baseAddress, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
                return String(cString: buffer)
            }
        }

        fileprivate static func matches(_ source: String, addresses: Set<String>) -> Bool {
            let host = InsightsViewModel.host(source)
            if addresses.contains(host) { return true }
            guard host.contains(":"), let canonical = normalized(host) else { return false }
            return addresses.contains(canonical)
        }
    }

    struct RuleFilter: Equatable {
        let number: Int
        let title: String
    }

    enum ActiveFilter: Equatable {
        case device(DeviceFilter), rule(RuleFilter), outbound(String), query(String)

        var title: String {
            switch self {
            case .device(let device): return device.title
            case .rule(let rule): return rule.title
            case .outbound(let name), .query(let name): return name
            }
        }
    }

    static func deviceFilter(for device: DeviceRecord, policy: Policy = Policy()) -> DeviceFilter {
        var addresses = Set(device.ipv6 ?? [])
        addresses.insert(device.ipv4)
        return DeviceFilter(title: device.title(policy), addresses: addresses)
    }

    static func activity(flows: [HP_Flow], addresses: Set<String>) -> DeviceActivity {
        let normalized = Set(addresses.lazy.compactMap(DeviceFilter.normalized))
        var breakdown = InsightsViewModel.Breakdown()
        for flow in flows where DeviceFilter.matches(flow.source, addresses: normalized) {
            breakdown.add(flow)
        }
        let total = breakdown.total
        return DeviceActivity(connections: total.connections, download: total.download, upload: total.upload,
                              topHosts: breakdown.shares(breakdown.hosts, limit: 3))
    }

    var deviceFilter: DeviceFilter? { didSet { if deviceFilter != oldValue { refresh() } } }
    var ruleFilter: RuleFilter? { didSet { if ruleFilter != oldValue { refresh() } } }
    var scope: Scope = .gateway { didSet { if scope != oldValue { refresh(recount: true) } } }
    var outboundFilter: String? { didSet { if outboundFilter != oldValue { refresh(recount: true) } } }
    private(set) var outboundChips: [Chip] = []
    var paused = false {
        didSet {
            if !paused, let pending {
                snapshot = pending
                self.pending = nil
            }
        }
    }
    var query = "" { didSet { if query != oldValue { refresh() } } }
    var sort: (key: SortKey, ascending: Bool)? { didSet { refresh() } }
    private(set) var rows: [Row] = []
    var countText: String { "\(rows.count) 条" }
    private typealias Snapshot = (gateway: [HP_Flow], local: [HP_Flow])
    private var snapshot: Snapshot = ([], []) { didSet { refresh(recount: true) } }
    private var pending: Snapshot?

    var activeFilters: [ActiveFilter] {
        var filters: [ActiveFilter] = []
        if let deviceFilter { filters.append(.device(deviceFilter)) }
        if let ruleFilter { filters.append(.rule(ruleFilter)) }
        if let outboundFilter { filters.append(.outbound(outboundFilter)) }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { filters.append(.query(text)) }
        return filters
    }

    mutating func clear(_ filter: ActiveFilter) {
        switch filter {
        case .device: deviceFilter = nil
        case .rule: ruleFilter = nil
        case .outbound: outboundFilter = nil
        case .query: query = ""
        }
    }

    func summary(selection: IndexSet? = nil) -> ConnectionSummary {
        var breakdown = InsightsViewModel.Breakdown()
        if let selection {
            for index in selection where rows.indices.contains(index) {
                let row = rows[index]
                breakdown.add(row.flow, outbound: row.outbound)
            }
        } else {
            for row in rows { breakdown.add(row.flow, outbound: row.outbound) }
        }
        let total = breakdown.total
        return ConnectionSummary(count: breakdown.count, active: total.connections, download: total.download, upload: total.upload,
                                 outbounds: breakdown.shares(breakdown.outbounds, limit: 4),
                                 hosts: breakdown.shares(breakdown.hosts, limit: 4))
    }

    mutating func update(gateway: HP_Traffic, local: HP_Traffic, running: Bool) {
        let next: Snapshot = (running ? gateway.connections : [], local.connections)
        if paused { pending = next }
        else { snapshot = next }
    }

    private mutating func refresh(recount: Bool = false) {
        let flows = scope == .gateway ? snapshot.gateway : snapshot.local
        var counts: [String: Int] = [:]
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        rows = flows.compactMap { flow in
            let trace = TraceViewModel(flow)
            if recount { counts[trace.final, default: 0] += 1 }
            if let outboundFilter, trace.final != outboundFilter { return nil }
            if let ruleFilter {
                let rule = flow.trace.rule
                guard rule.kind == "exception", Int(rule.number) == ruleFilter.number else { return nil }
            }
            if let deviceFilter, !DeviceFilter.matches(flow.source, addresses: deviceFilter.addresses) { return nil }
            guard text.isEmpty || trace.searchKeys.contains(where: { $0.localizedCaseInsensitiveContains(text) }) else { return nil }
            return Row(trace)
        }
        if recount {
            if let outboundFilter, counts[outboundFilter] == nil { counts[outboundFilter] = 0 }
            outboundChips = counts.map { Chip(name: $0.key, count: $0.value) }.sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        if let sort {
            // Swift's stable sort keeps ties in snapshot order in either direction.
            rows.sort { sort.ascending ? $0.precedes($1, by: sort.key) : $1.precedes($0, by: sort.key) }
        }
    }
}
