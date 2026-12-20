import Foundation

struct RulesViewModel {
    struct Row: Equatable {
        let index: Int
        let value: String
        let kind: String
        let kindTitle: String
        let kindSymbol: String
        let scope: String
        let scopeSymbol: String
        let outbound: String
    }

    let rows: [Row]

    init(rules: [RoutingRule], devices: [DeviceRecord], policies: [String: Policy]) {
        rows = rules.enumerated().map { index, rule in
            let kindTitle: String, kindSymbol: String
            switch rule.kind {
            case "domain": (kindTitle, kindSymbol) = ("完整域名", "globe")
            case "ip_cidr": (kindTitle, kindSymbol) = ("IP 网段", "number")
            default: (kindTitle, kindSymbol) = ("域名后缀", "text.magnifyingglass")
            }
            let scope: String, scopeSymbol: String
            switch rule.mac {
            case "": (scope, scopeSymbol) = ("全局", "globe.asia.australia")
            case "local": (scope, scopeSymbol) = ("本机", "laptopcomputer")
            default:
                let policy = policies[rule.mac] ?? Policy()
                scope = devices.first { $0.mac == rule.mac }?.title(policy) ?? rule.mac
                scopeSymbol = policy.icon
            }
            return Row(index: index, value: rule.value, kind: rule.kind, kindTitle: kindTitle,
                       kindSymbol: kindSymbol, scope: scope, scopeSymbol: scopeSymbol, outbound: rule.outbound)
        }
    }

    static func moving(_ rules: [RoutingRule], from indexes: IndexSet, to destination: Int) -> [RoutingRule] {
        // Drop positions refer to the list before the dragged rows are removed.
        let insertion = destination - indexes.count(in: 0..<destination)
        var result = removing(rules, at: indexes)
        result.insert(contentsOf: indexes.map { rules[$0] }, at: insertion)
        return result
    }

    static func removing(_ rules: [RoutingRule], at indexes: IndexSet) -> [RoutingRule] {
        rules.indices.compactMap { indexes.contains($0) ? nil : rules[$0] }
    }
}
