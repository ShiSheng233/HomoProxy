import Foundation

struct InsightsViewModel: Equatable {
    struct Share: Equatable {
        let name: String
        let connections: Int
        let download: Int64
        let upload: Int64
        var bytes: Int64 { download + upload }
        let fraction: Double
    }

    let outbounds: [Share]
    let hosts: [Share]
    let devices: [Share]
    let totalConnections: Int
    let totalDownload: Int64
    let totalUpload: Int64
    let ruleHits: [Int: Int]
    let nodeLoad: [String: Int]
    var isEmpty: Bool { totalConnections == 0 && totalDownload + totalUpload == 0 }
    static let empty = InsightsViewModel(flows: [])

    struct Totals {
        var connections = 0
        var download: Int64 = 0
        var upload: Int64 = 0
        var bytes: Int64 { download + upload }

        mutating func add(_ other: Totals) {
            connections += other.connections
            download += other.download
            upload += other.upload
        }
    }

    struct Breakdown {
        private(set) var count = 0
        private(set) var total = Totals()
        private(set) var outbounds: [String: Totals] = [:]
        private(set) var hosts: [String: Totals] = [:]
        private(set) var devices: [String: Totals] = [:]

        mutating func add(_ flow: HP_Flow, outbound: String? = nil, device: String? = nil) {
            let sample = Totals(connections: flow.active ? 1 : 0, download: flow.downloadBytes, upload: flow.uploadBytes)
            count += 1
            total.add(sample)
            let host = flow.domain.isEmpty ? InsightsViewModel.host(flow.destination) : flow.domain
            hosts[host, default: Totals()].add(sample)
            if let outbound { outbounds[outbound, default: Totals()].add(sample) }
            if let device { devices[device, default: Totals()].add(sample) }
        }

        func shares(_ groups: [String: Totals], limit: Int, mergeOthers: Bool = false) -> [Share] {
            let sorted = groups.sorted { left, right in
                if left.value.bytes != right.value.bytes { return left.value.bytes > right.value.bytes }
                if left.value.connections != right.value.connections { return left.value.connections > right.value.connections }
                return left.key.localizedStandardCompare(right.key) == .orderedAscending
            }
            let count = max(0, limit)
            var used = 0.0
            func share(_ name: String, _ value: Totals) -> Share {
                let ratio = total.bytes > 0 ? Double(value.bytes) / Double(total.bytes) :
                    Double(value.connections) / Double(max(1, total.connections))
                // Bound accumulated rounding error, including the merged tail.
                let fraction = min(1 - used, ratio)
                used += fraction
                return Share(name: name, connections: value.connections, download: value.download,
                             upload: value.upload, fraction: fraction)
            }
            var result = sorted.prefix(count).map { share($0.key, $0.value) }
            if mergeOthers && sorted.count > count {
                let others = sorted.dropFirst(count).reduce(into: Totals()) { $0.add($1.value) }
                result.append(share("其他", others))
            }
            return result
        }
    }

    init(flows: [HP_Flow], deviceName: (String) -> String? = { _ in nil }, limit: Int = 5) {
        var breakdown = Breakdown()
        var hits: [Int: Int] = [:]
        var load: [String: Int] = [:]
        var tags = Set<String>()
        for flow in flows {
            let source = Self.host(flow.source)
            breakdown.add(flow, outbound: TraceViewModel.finalOutbound(flow), device: deviceName(source) ?? source)

            guard flow.active else { continue }
            let rule = flow.trace.rule
            if rule.kind == "exception", rule.number > 0 { hits[Int(rule.number), default: 0] += 1 }
            tags.removeAll(keepingCapacity: true)
            tags.insert(flow.outbound)
            for hop in flow.trace.hops {
                tags.insert(hop.tag)
                tags.insert(hop.selected)
            }
            for tag in tags where !tag.isEmpty { load[tag, default: 0] += 1 }
        }
        totalConnections = breakdown.total.connections
        totalDownload = breakdown.total.download
        totalUpload = breakdown.total.upload
        ruleHits = hits
        nodeLoad = load

        outbounds = breakdown.shares(breakdown.outbounds, limit: limit, mergeOthers: true)
        hosts = breakdown.shares(breakdown.hosts, limit: limit)
        devices = breakdown.shares(breakdown.devices, limit: limit, mergeOthers: true)
    }

    static func host(_ endpoint: String) -> String {
        if endpoint.first == "[", let end = endpoint.firstIndex(of: "]") {
            return String(endpoint[endpoint.index(after: endpoint.startIndex)..<end])
        }
        // A bare IPv6 address has multiple colons and no port delimiter.
        guard let colon = endpoint.firstIndex(of: ":"), colon == endpoint.lastIndex(of: ":") else { return endpoint }
        return String(endpoint[..<colon])
    }
}
