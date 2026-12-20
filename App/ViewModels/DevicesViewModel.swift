import Foundation
import Network

/// Selection belongs to a device, not a row number. Only the most recent
/// counter sample is retained. Search and sorting never advance the clock.
@MainActor
final class DevicesViewModel {
    enum Filter: Int, CaseIterable { case all, managed, direct }
    enum Sort: Int, CaseIterable { case ip, name, lastSeen }

    struct Row {
        let record: DeviceRecord
        let policy: Policy
        let name: String
        fileprivate(set) var vendor: String
        let address: String
        let summary: String
        let tcp: Int64?
        let udp: Int64?
        let uploadRate: Double?
        let downloadRate: Double?
        var mac: String { record.mac }
    }

    var query = "" { didSet { if query != oldValue { project() } } }
    var filter: Filter = .all { didSet { if filter != oldValue { project() } } }
    var sort: Sort = .ip { didSet { if sort != oldValue { project() } } }
    var vendors = VendorIndex("") {
        didSet {
            for i in allRows.indices {
                let mac = allRows[i].mac
                allRows[i].vendor = vendors.vendor(mac)
            }
            project()
        }
    }

    private(set) var rows: [Row] = []
    private(set) var selected: Row?
    var selectedMAC: String? { selected?.mac }
    var totalCount: Int { allRows.count }
    private var preferredMAC: String?
    private var allRows: [Row] = []
    private var previous: Sample?
    private var statistics: [String: Metrics] = [:]

    func select(_ mac: String?) {
        guard let mac else {
            // An empty search result can cause a table to deselect itself.
            if !rows.isEmpty { preferredMAC = nil }
            selected = nil
            return
        }
        guard let id = HardwareAddress.canonical(mac), let row = rows.first(where: { $0.mac == id }) else { return }
        preferredMAC = id
        selected = row
    }

    /// Pass the same monotonic timestamp when rendering one status more than once.
    func update(from model: HomeViewModel, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        update(devices: model.devices, settings: model.settings, status: model.status,
               connected: model.connected, at: time)
    }

    func update(devices: [DeviceRecord], settings: GatewaySettings, status: HP_Status,
                connected: Bool, at time: TimeInterval) {
        var records: [String: DeviceRecord] = [:]
        var policies: [String: Policy] = [:]
        for var device in devices {
            guard let id = HardwareAddress.canonical(device.mac) else { continue }
            if let old = records[id], old.lastSeen >= device.lastSeen { continue }
            device.mac = id
            records[id] = device
        }
        for (key, policy) in settings.devices {
            guard let id = HardwareAddress.canonical(key) else { continue }
            if id == key || policies[id] == nil { policies[id] = policy }
            if records[id] == nil { records[id] = DeviceRecord(mac: id) }
        }

        if connected && status.running && status.ready && status.traffic.running && time.isFinite {
            sample(records: records, policies: policies, settings: settings, status: status, at: time)
        } else {
            previous = nil
            statistics.removeAll()
        }
        allRows = records.values.map { record in
            let policy = policies[record.mac] ?? Policy()
            let metrics = statistics[record.mac]
            let address = !record.ipv4.isEmpty ? record.ipv4 :
                (!policy.fixed.isEmpty ? policy.fixed : record.ipv6?.first ?? "")
            let summary: String
            if !connected { summary = "状态未知" }
            else if !status.running { summary = "家庭服务已停止" }
            else if !status.ready { summary = "等待网关就绪" }
            else if policy.managed && !status.traffic.running { summary = "代理状态未知" }
            else if policy.managed && record.seen6 && !record.seen4 && !record.granted { summary = "已观察到 IPv6 流量" }
            else { summary = record.routeSummary(policy) }
            return Row(record: record, policy: policy, name: record.title(policy), vendor: vendors.vendor(record.mac),
                       address: address, summary: summary, tcp: metrics?.tcp, udp: metrics?.udp,
                       uploadRate: metrics?.up, downloadRate: metrics?.down)
        }
        project()
    }

    private func project() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let exactIP = Self.addressKey(term)
        let compact = term.filter { !":-.".contains($0) }
        let macSearch = exactIP == nil && (4...12).contains(compact.count) && compact.allSatisfy(\.isHexDigit)
        rows = allRows.filter { row in
            if filter == .managed && !row.policy.managed || filter == .direct && row.policy.managed { return false }
            if term.isEmpty { return true }
            if macSearch && row.mac.replacingOccurrences(of: ":", with: "").contains(compact) { return true }
            if let exactIP, exactIP.count == 16,
               row.record.ipv6?.contains(where: { Self.addressKey($0) == exactIP }) == true { return true }
            let fields = [row.name, row.record.hostname, row.vendor, row.mac, row.record.ipv4, row.policy.fixed]
            return (fields + (row.record.ipv6 ?? [])).contains { $0.lowercased().contains(term) }
        }
        var keys: [String: Data] = [:]
        if sort == .ip {
            for row in rows { keys[row.mac] = Self.addressKey(row.address) }
        }
        rows.sort { a, b in
            switch sort {
            case .ip:
                let lhs = keys[a.mac], rhs = keys[b.mac]
                if let lhs, let rhs {
                    if lhs.count != rhs.count { return lhs.count < rhs.count }
                    if lhs != rhs { return lhs.lexicographicallyPrecedes(rhs) }
                } else if lhs != rhs { return lhs != nil }
            case .name:
                let order = a.name.localizedStandardCompare(b.name)
                if order != .orderedSame { return order == .orderedAscending }
            case .lastSeen:
                if a.record.lastSeen != b.record.lastSeen { return a.record.lastSeen > b.record.lastSeen }
            }
            return a.mac < b.mac
        }
        if preferredMAC == nil { preferredMAC = rows.first?.mac }
        // A temporary fallback must not overwrite the user's earlier selection.
        selected = rows.first { $0.mac == preferredMAC } ?? rows.first
    }

    // Compare network-order bytes, so 10 follows 2, and equivalent compressed
    // and expanded IPv6 forms match. Scoped addresses never identify a flow.
    private static func addressKey(_ text: String) -> Data? {
        guard !text.isEmpty, !text.contains("%") else { return nil }
        if text.contains(":") { return IPv6Address(text)?.rawValue }
        return IPv4Address(text)?.rawValue
    }

    nonisolated static func routedKey(_ text: String) -> Data? {
        guard !text.isEmpty, !text.contains("%") else { return nil }
        if text.contains(":") {
            guard let ip = IPv6Address(text), !ip.isLinkLocal, !ip.isLoopback,
                  !ip.isMulticast, !ip.isAny else { return nil }
            return ip.rawValue
        }
        guard let ip = IPv4Address(text), !ip.isLinkLocal, !ip.isLoopback,
              !ip.isMulticast, ip != .any, ip != .broadcast else { return nil }
        return ip.rawValue
    }

    private struct Counters: Equatable {
        let tcp, udp, up, down: Int64
    }
    private struct Sample: Equatable {
        let time: TimeInterval
        let network: String
        let revision: Int64
        let gateway: String
        var owners: [Data: String] = [:]
        var counters: [String: [Data: Counters]] = [:]
    }
    private struct Metrics {
        var tcp: Int64 = 0
        var udp: Int64 = 0
        var up: Double?
        var down: Double?
    }

    private func sample(records: [String: DeviceRecord], policies: [String: Policy], settings: GatewaySettings,
                        status: HP_Status, at time: TimeInterval) {
        var current = Sample(time: time, network: settings.networkKey,
                             revision: status.revision, gateway: status.vmMac)
        var ambiguous = Set<String>()
        // Account for all owners before filtering or sorting. A saved
        // reservation is not proof that the device currently owns an address.
        for d in records.values {
            for text in [d.ipv4] + (d.ipv6 ?? []) {
                guard let key = Self.routedKey(text) else { continue }
                if let other = current.owners[key], other != d.mac {
                    ambiguous.insert(other)
                    ambiguous.insert(d.mac)
                    current.owners[key] = ""
                } else { current.owners[key] = d.mac }
            }
        }
        for source in status.traffic.devices {
            guard let key = Self.routedKey(source.source), let mac = current.owners[key],
                  let device = records[mac], policies[mac]?.managed == true,
                  key.count == 4 ? device.seen4 : (status.ipv6Ready && device.seen6) else { continue }
            guard current.counters[mac]?[key] == nil, source.uploadBytes >= 0, source.downloadBytes >= 0,
                  source.tcpConnections >= 0, source.udpConnections >= 0 else {
                ambiguous.insert(mac)
                continue
            }
            current.counters[mac, default: [:]][key] = Counters(tcp: source.tcpConnections, udp: source.udpConnections,
                                                               up: source.uploadBytes, down: source.downloadBytes)
        }
        for mac in ambiguous { current.counters[mac] = nil }
        if current == previous { return }
        let prior = previous
        previous = current
        statistics.removeAll(keepingCapacity: true)
        let elapsed = time - (prior?.time ?? time)
        // Gateway status normally arrives once a second. A gap, reconnect,
        // reset or topology change starts a fresh measurement interval.
        let continuous = elapsed > 0 && elapsed <= 5 && prior?.revision == current.revision &&
            prior?.network == current.network && prior?.gateway == current.gateway
        for (mac, sources) in current.counters {
            let old = prior?.counters[mac]
            var comparable = continuous && old?.count == sources.count
            var metrics = Metrics()
            var up = 0.0, down = 0.0
            var reliable = true
            for (ip, count) in sources {
                if let former = prior?.owners[ip], former != mac { reliable = false; break }
                let tcp = metrics.tcp.addingReportingOverflow(count.tcp)
                let udp = metrics.udp.addingReportingOverflow(count.udp)
                guard !tcp.overflow, !udp.overflow else { reliable = false; break }
                metrics.tcp = tcp.partialValue
                metrics.udp = udp.partialValue
                guard let last = old?[ip], count.up >= last.up, count.down >= last.down else {
                    comparable = false
                    continue
                }
                up += Double(count.up - last.up)
                down += Double(count.down - last.down)
            }
            guard reliable, !metrics.tcp.addingReportingOverflow(metrics.udp).overflow else { continue }
            if comparable && (up / elapsed).isFinite && (down / elapsed).isFinite {
                metrics.up = up / elapsed
                metrics.down = down / elapsed
            }
            statistics[mac] = metrics
        }
    }
}
