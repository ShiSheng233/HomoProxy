import Foundation
import SwiftProtobuf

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

    var scope: Scope = .gateway { didSet { if scope != oldValue { refresh() } } }
    var query = "" { didSet { if query != oldValue { refresh() } } }
    var sort: (key: SortKey, ascending: Bool)? { didSet { refresh() } }
    private(set) var rows: [Row] = []
    var countText: String { "\(rows.count) 条" }
    private var gatewayFlows: [HP_Flow] = []
    private var localFlows: [HP_Flow] = []

    mutating func update(gateway: HP_Traffic, local: HP_Traffic, running: Bool) {
        gatewayFlows = running ? gateway.connections : []
        localFlows = local.connections
        refresh()
    }

    private mutating func refresh() {
        let flows = scope == .gateway ? gatewayFlows : localFlows
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        rows = flows.compactMap { flow in
            let trace = TraceViewModel(flow)
            guard text.isEmpty || trace.searchKeys.contains(where: { $0.localizedCaseInsensitiveContains(text) }) else { return nil }
            return Row(trace)
        }
        if let sort {
            // Swift's stable sort keeps ties in snapshot order in either direction.
            rows.sort { sort.ascending ? $0.precedes($1, by: sort.key) : $1.precedes($0, by: sort.key) }
        }
    }
}
