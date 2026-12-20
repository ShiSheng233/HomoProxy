import Foundation

struct LatencyResult: Equatable {
    let delay: Int?
    let error: String?
    let testedAt: Date
}

extension LatencyResult {
    init(_ value: HP_LatencyResult) {
        delay = value.delayMs == 0 ? nil : Int(value.delayMs)
        error = value.error.isEmpty ? nil : value.error
        testedAt = Date(timeIntervalSince1970: TimeInterval(value.testedAt))
    }
}

struct LatencyViewModel {
    enum Grade { case fast, medium, slow, failed, untested, testing }

    static func text(_ result: LatencyResult?, testing: Bool = false) -> String {
        if testing { return "测速中" }
        guard let result else { return "未测" }
        guard let delay = result.delay, delay > 0 else { return result.error ?? "超时" }
        return "\(delay) ms"
    }

    // SFM / Clash Verge style ranges, in milliseconds.
    static func grade(_ result: LatencyResult?, testing: Bool = false) -> Grade {
        if testing { return .testing }
        guard let result else { return .untested }
        guard let delay = result.delay, delay > 0 else { return .failed }
        if delay < 300 { return .fast }
        return delay < 800 ? .medium : .slow
    }

    static func sorted(nodes: [PolicyViewModel.Node], by latency: [String: LatencyResult]) -> [PolicyViewModel.Node] {
        // Stable sort retains the profile order for ties and unavailable results.
        func key(_ node: PolicyViewModel.Node) -> Int {
            guard let delay = latency[node.tag]?.delay, delay > 0 else { return .max }
            return delay
        }
        return nodes.sorted { key($0) < key($1) }
    }

    #if DEBUG
    static func preview(_ tag: String) -> HP_LatencyResult {
        HP_LatencyResult.with {
            $0.tag = tag
            $0.testedAt = 1_800_000_000
            switch tag {
            case "大阪": $0.delayMs = 386
            case "新加坡": $0.delayMs = 918
            case "洛杉矶": $0.error = "超时"
            case "东京", "影音": $0.delayMs = 82
            case "直连": $0.delayMs = 15
            default: $0.delayMs = 47
            }
        }
    }
    #endif
}
