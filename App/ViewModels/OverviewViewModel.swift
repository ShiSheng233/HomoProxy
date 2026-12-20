import Foundation

struct GatewayRate {
    let time: TimeInterval
    let upload: Double
    let download: Double
}

struct RateStats: Equatable {
    let peakDownload, peakUpload, averageDownload, averageUpload: Double
}

/// Counters come from the gateway. Reset the baseline when the worker restarts
/// or the overview returns after a gap instead of plotting a misleading spike.
struct RateHistory {
    static let window: TimeInterval = 60
    private var previous: (time: TimeInterval, upload: Int64, download: Int64)?
    private(set) var samples: [GatewayRate]

    init(samples: [GatewayRate] = []) {
        self.samples = samples
    }

    func sample(nearest time: TimeInterval) -> GatewayRate? {
        samples.min { abs($0.time - time) < abs($1.time - time) }
    }

    // The right edge is the latest sample even while the plot is still filling.
    func sample(atFraction fraction: Double) -> GatewayRate? {
        guard let last = samples.last, fraction.isFinite else { return nil }
        return sample(nearest: last.time - (1 - fraction) * Self.window)
    }

    func stats(in range: ClosedRange<Double>? = nil) -> RateStats? {
        guard let last = samples.last else { return nil }
        let range = range ?? 0...1
        var peakDown = 0.0, peakUp = 0.0, down = 0.0, up = 0.0, count = 0.0
        for sample in samples {
            let fraction = 1 - (last.time - sample.time) / Self.window
            guard range.contains(fraction) else { continue }
            peakDown = max(peakDown, sample.download)
            peakUp = max(peakUp, sample.upload)
            down += sample.download
            up += sample.upload
            count += 1
        }
        guard count > 0 else { return nil }
        return RateStats(peakDownload: peakDown, peakUpload: peakUp, averageDownload: down / count, averageUpload: up / count)
    }

    mutating func update(_ traffic: HP_Traffic, live: Bool, sampleTime: TimeInterval) {
        guard live else {
            previous = nil
            samples.removeAll(keepingCapacity: true)
            return
        }
        let now = sampleTime
        let up = max(Int64(0), traffic.uploadBytes)
        let down = max(Int64(0), traffic.downloadBytes)
        if let previous {
            let interval = now - previous.time
            if interval > 4 || up < previous.upload || down < previous.download {
                samples.removeAll(keepingCapacity: true)
            } else {
                // The menu and local proxy can cause extra renders between
                // the gateway's once-per-second status deliveries.
                guard interval >= 0.8 else { return }
                if up == previous.upload && down == previous.download && interval < 1.5 { return }
                let rate = GatewayRate(time: now, upload: Double(up - previous.upload) / interval,
                                       download: Double(down - previous.download) / interval)
                samples.append(rate)
                samples.removeAll { now - $0.time > Self.window }
            }
        }
        previous = (now, up, down)
    }

    #if DEBUG
    static func previewSamples() -> [GatewayRate] {
        let up: [Double] = [
            0.32, 0.41, 0.37, 0.51, 1.64, 1.18, 1.59, 0.62, 0.69, 0.71,
            0.26, 0.34, 0.38, 0.61, 0.4, 0.6, 1.93, 1.38, 1.27, 0.48,
            0.53, 0.49, 0.92, 0.85, 1.57, 1.18, 1.41, 0.51, 0.45, 0.61, 0.784
        ]
        let down: [Double] = [
            2.31, 2.4, 1.96, 2.27, 2.28, 2.74, 5.12, 4.75, 5.32, 3.32,
            3.1, 3.34, 2.71, 3.15, 5.41, 5.14, 6.69, 7.26, 5.84, 4.31,
            4.28, 3.04, 3.33, 3.04, 2.96, 3.56, 5.17, 5.74, 5.21, 4.98, 4.28
        ]
        var points: [GatewayRate] = []
        for index in up.indices {
            let sample = GatewayRate(time: Double(index) * 2, upload: up[index] * 1_000_000,
                                     download: down[index] * 1_000_000)
            points.append(sample)
        }
        return points
    }
    #endif
}

enum RateScale {
    static let units: [String] = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s", "PB/s", "EB/s"]

    static func format(_ rate: Double) -> (number: String, unit: String) {
        var value = rate
        var index = 0
        while value >= 999.5 && index < units.count - 1 {
            value /= 1000
            index += 1
        }
        let precision: String
        if index == 0 || value >= 99.95 { precision = "%.0f" }
        else if value >= 9.995 { precision = "%.1f" }
        else { precision = "%.2f" }
        return (String(format: precision, value), units[index])
    }

    static func ceiling(for peak: Double) -> Double {
        let magnitude = pow(10.0, floor(log10(max(1.0, peak))))
        let steps: [Double] = [1, 2, 3, 4, 5, 6, 8, 10]
        for step in steps where step * magnitude >= peak { return step * magnitude }
        return 10 * magnitude
    }
}

enum OverviewViewModel {
    struct ActivityLine: Equatable {
        let title: String
        let detail: String
        let trailing: String
        let symbol: String?
    }

    struct Activity: Equatable {
        let deviceTotal: Int64?
        let devices: [ActivityLine]
        let connectionTotal: Int64?
        let connections: [ActivityLine]
    }

    static func activity(devices: [DeviceRecord], policies: [String: Policy], traffic: HP_Traffic, live: Bool) -> Activity {
        guard live else {
            return Activity(deviceTotal: nil, devices: [], connectionTotal: nil, connections: [])
        }
        var owners: [String: DeviceRecord] = [:]
        for device in devices {
            if !device.ipv4.isEmpty { owners[device.ipv4] = device }
            for ip in device.ipv6 ?? [] { owners[ip] = device }
        }
        var active: [String: (ip: String, count: Int64)] = [:]
        for item in traffic.devices {
            let count = item.tcpConnections + item.udpConnections
            guard count > 0 else { continue }
            let key = owners[item.source]?.mac ?? item.source
            var entry = active[key] ?? (ip: item.source, count: 0)
            entry.count += count
            if !item.source.contains(":") { entry.ip = item.source }
            active[key] = entry
        }
        let ordered = active.sorted { left, right in
            if left.value.count == right.value.count { return left.key < right.key }
            return left.value.count > right.value.count
        }
        let deviceLines = ordered.prefix(3).map { key, entry in
            let policy = policies[key] ?? Policy()
            return ActivityLine(title: owners[entry.ip]?.title(policy) ?? entry.ip, detail: entry.ip,
                                trailing: "\(entry.count) 个连接", symbol: policy.icon)
        }
        let connections = traffic.connections.lazy.filter(\.active).prefix(3).map { flow in
            let source = owners[flow.source].map { $0.title(policies[$0.mac] ?? Policy()) } ?? flow.source
            return ActivityLine(title: flow.domain.isEmpty ? flow.destination : flow.domain,
                                detail: source + "  " + flow.network.uppercased(),
                                trailing: visible(flow.outbound), symbol: nil)
        }
        return Activity(deviceTotal: Int64(active.count), devices: deviceLines,
                        connectionTotal: traffic.tcpConnections + traffic.udpConnections, connections: Array(connections))
    }

    private static func visible(_ value: String) -> String { value.isEmpty ? "—" : value }
}
