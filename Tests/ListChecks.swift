import Foundation
import SwiftProtobuf

private struct ListChecks {
    var count = 0

    mutating func expect(_ value: Bool, _ reason: String, line: Int = #line) throws {
        guard value else { throw Validation.message("ListChecks.swift:\(line) \(reason)") }
        count += 1
    }
}

func checkConnectionList() throws -> Int {
    var checks = ListChecks()
    func flow(_ id: Int64, _ source: Int, _ target: String, _ rule: Int32, _ outbound: String,
              _ network: String, _ down: Int64, _ up: Int64, _ active: Bool) -> HP_Flow {
        HP_Flow.with {
            $0.id = id
            $0.startedAt = 100
            $0.source = "192.168.1.\(source)"
            $0.destination = "192.0.2.\(id)"
            $0.domain = target
            $0.trace.rule.kind = "profile"
            $0.trace.rule.number = rule
            $0.outbound = outbound
            $0.network = network
            $0.downloadBytes = down
            $0.uploadBytes = up
            $0.active = active
        }
    }
    var gateway = HP_Traffic()
    gateway.connections = [
        flow(4, 10, "site10", 2, "node2", "tcp", 1_000_000, 2_000_000, true),
        flow(2, 2, "site10", 10, "node10", "tcp", 900_000, 900_000, false),
        flow(3, 10, "site2", 10, "node2", "udp", 900_000, 900_000, false),
        flow(1, 2, "site2", 2, "node10", "udp", 1_000_000, 1_000_000, false)
    ]
    gateway.connections[0].trace.hops = [HP_RouteHop.with { $0.tag = "Studio"; $0.reason = "manual" }]
    let local = HP_Traffic.with { snapshot in
        snapshot.connections = [HP_Flow.with { $0.destination = "localhost"; $0.trace.finalType = "direct" }]
    }
    var list = ConnectionsViewModel()
    list.update(gateway: gateway, local: local, running: true)
    func ids() -> [Int64] { list.rows.map { $0.flow.id } }
    try checks.expect(ids() == [4, 2, 3, 1] && list.countText == "4 条", "连接快照顺序或计数错误")
    let columns: [(ConnectionsViewModel.SortKey, String, [Int64], [Int64])] = [
        (.source, "来源", [2, 1, 4, 3], [4, 3, 2, 1]),
        (.target, "目标", [3, 1, 4, 2], [4, 2, 3, 1]),
        (.rule, "命中规则", [4, 1, 2, 3], [2, 3, 4, 1]),
        (.outbound, "出口", [4, 3, 2, 1], [2, 1, 4, 3]),
        (.network, "类型", [4, 2, 3, 1], [3, 1, 4, 2]),
        (.download, "下载", [2, 3, 4, 1], [4, 1, 2, 3]),
        (.upload, "上传", [2, 3, 1, 4], [4, 1, 2, 3]),
        (.state, "状态", [4, 2, 3, 1], [2, 3, 1, 4])
    ]
    for (key, title, ascending, descending) in columns {
        try checks.expect(key.title == title && ConnectionsViewModel.key(forColumn: title) == key, "列名映射错误：\(title)")
        list.sort = (key, true)
        try checks.expect(ids() == ascending, "\(title)升序或同值顺序错误")
        list.sort = (key, false)
        try checks.expect(ids() == descending, "\(title)降序或同值顺序错误")
    }
    list.sort = nil
    try checks.expect(ids() == [4, 2, 3, 1], "清除排序后未恢复快照顺序")
    list.query = "  stUdio\n"
    try checks.expect(ids() == [4] && list.countText == "1 条", "未按历史策略组搜索")
    let row = list.rows[0]
    try checks.expect(row.target == "site10" && row.network == "TCP" && row.rule == "配置规则 #2" &&
                      row.summary.contains("Studio") && row.outbound == "node2", "连接路径或目标显示错误")
    try checks.expect(row.download == ByteCountFormatter.string(fromByteCount: 1_000_000, countStyle: .file) &&
                      row.upload == ByteCountFormatter.string(fromByteCount: 2_000_000, countStyle: .file), "流量列格式错误")
    list.query = "192.0.2.1"
    try checks.expect(ids() == [1], "显示域名时无法搜索目标地址")
    list.query = "missing"
    try checks.expect(list.rows.isEmpty && list.countText == "0 条", "无匹配时仍显示连接")
    list.query = ""
    list.update(gateway: gateway, local: local, running: false)
    try checks.expect(list.rows.isEmpty, "网关停止时仍显示历史连接")
    list.scope = .local
    try checks.expect(list.rows.first?.target == "localhost" && list.rows.first?.outbound == "直连", "网关停止时本机连接或直连标签错误")

    list.scope = .gateway
    var changed = row.flow
    changed.downloadBytes += 1
    changed.uploadBytes += 2
    changed.active = false
    gateway.connections = [changed]
    list.update(gateway: gateway, local: local, running: true)
    try checks.expect(list.rows.first?.id == row.id, "计数或状态更新导致选中项丢失")
    let edits: [(inout HP_Flow) -> Void] = [
        { $0.id += 1 }, { $0.startedAt += 1 }, { $0.source += "0" }, { $0.destination += "0" }, { $0.trace.index += 1 }
    ]
    gateway.connections = edits.map { edit in
        var copy = changed
        edit(&copy)
        return copy
    }
    list.update(gateway: gateway, local: local, running: true)
    try checks.expect(Set(list.rows.map(\.id) + [row.id]).count == 6, "复用编号或路径变动后误选其他连接")
    return checks.count
}

func checkOverview() throws -> Int {
    var checks = ListChecks()
    var history = RateHistory()
    var traffic = HP_Traffic()
    func sample(_ time: TimeInterval, _ up: Int64, _ down: Int64) {
        traffic.uploadBytes = up
        traffic.downloadBytes = down
        history.update(traffic, live: true, sampleTime: time)
    }
    sample(0, 0, 0)
    sample(2, 10, 20)
    try checks.expect(history.samples.last?.upload == 5 && history.samples.last?.download == 10, "未按采样间隔计算速率")
    sample(7, 100, 200)
    try checks.expect(history.samples.isEmpty, "长时间断开后仍显示旧曲线")
    sample(8, 104, 208)
    try checks.expect(history.samples.last?.download == 8, "中断后没有重设基线")
    sample(9, 105, 1)
    try checks.expect(history.samples.isEmpty, "下载计数回退未清空曲线")
    sample(10, 108, 5)
    try checks.expect(history.samples.last?.download == 4, "计数回退后未按新基线计算")
    sample(11, 0, 6)
    try checks.expect(history.samples.isEmpty, "上传计数回退未清空曲线")
    for t in 12...74 { sample(Double(t), Int64(t), Int64(t * 2)) }
    try checks.expect(history.samples.map(\.time) == (14...74).map { Double($0) }, "曲线未保留最近 60 秒的两端样本")
    history.update(traffic, live: false, sampleTime: 75)
    sample(76, 100, 200)
    try checks.expect(history.samples.isEmpty, "离线后跨会话计算速率")
    let formats: [(Double, String, String)] = [
        (0, "0", "B/s"), (999.49, "999", "B/s"), (999.5, "1.00", "KB/s"),
        (9_994, "9.99", "KB/s"), (9_995, "10.0", "KB/s"), (99_940, "99.9", "KB/s"),
        (99_950, "100", "KB/s"), (999_500, "1.00", "MB/s")
    ]
    for (rate, number, unit) in formats {
        try checks.expect(RateScale.format(rate) == (number, unit), "速率单位或小数位错误：\(rate)")
    }

    let mac = "02:00:00:00:00:09", v4 = "192.168.1.9", v6 = "2001:db8::9"
    let devices = [DeviceRecord(mac: mac, hostname: "tv", ipv4: v4, ipv6: [v6])]
    let policies = [mac: Policy(alias: "客厅电视", icon: "tv")]
    func source(_ ip: String, _ tcp: Int64, _ udp: Int64) -> HP_Source {
        HP_Source.with { $0.source = ip; $0.tcpConnections = tcp; $0.udpConnections = udp }
    }
    traffic.devices = [source("d", 1, 0), source("c", 3, 0), source(v6, 1, 2), source("b", 0, 3),
                       source(v4, 2, 0), source("idle", 0, 0)]
    traffic.tcpConnections = 7
    traffic.udpConnections = 5
    traffic.connections = [HP_Flow.with { $0.domain = "ended" }, HP_Flow.with {
        $0.active = true; $0.domain = "movie"; $0.source = v6; $0.network = "tcp"; $0.outbound = "media"
    }]
    for target in ["third", "second", "fourth"] {
        traffic.connections.append(HP_Flow.with { $0.active = true; $0.destination = target; $0.source = "b"; $0.network = "udp" })
    }
    func activity(_ live: Bool) -> OverviewViewModel.Activity {
        OverviewViewModel.activity(devices: devices, policies: policies, traffic: traffic, live: live)
    }
    let result = activity(true)
    try checks.expect(result.deviceTotal == 4 && result.devices.map(\.title) == ["客厅电视", "b", "c"], "设备合并、排名或三行限制错误")
    try checks.expect(result.devices.first == .init(title: "客厅电视", detail: v4, trailing: "5 个连接", symbol: "tv"), "双栈设备未合计或未优先显示 IPv4")
    try checks.expect(result.connectionTotal == 12 && result.connections.map(\.title) == ["movie", "third", "second"], "活跃连接顺序、总数或三行限制错误")
    try checks.expect(result.connections.first == .init(title: "movie", detail: "客厅电视  TCP", trailing: "media", symbol: nil), "连接来源名称或出口错误")
    try checks.expect(result.connections.last?.detail == "b  UDP" && result.connections.last?.trailing == "—", "未知来源或空出口显示错误")
    try checks.expect(activity(false) == .init(deviceTotal: nil, devices: [], connectionTotal: nil, connections: []), "离线时仍显示旧活动")
    return checks.count
}

func checkRuleList() throws -> Int {
    var checks = ListChecks()
    let mac = "02:00:00:00:00:01", absent = "02:00:00:00:00:02"
    let rules = [
        RoutingRule(kind: "domain", value: "a.test", outbound: "media"),
        RoutingRule(mac: "local", value: "b.test"),
        RoutingRule(mac: mac, kind: "ip_cidr", value: "192.0.2.0/24"),
        RoutingRule(mac: absent, value: "d.test"),
        RoutingRule(value: "e.test")
    ]
    let rows = RulesViewModel(rules: rules, devices: [DeviceRecord(mac: mac, hostname: "tv")],
                              policies: [mac: Policy(alias: "客厅电视", icon: "tv")]).rows
    try checks.expect(rows.map(\.index) == Array(rules.indices) && rows.map(\.value) == rules.map(\.value) &&
                      rows.map(\.outbound) == rules.map(\.outbound), "规则顺序或出口丢失")
    try checks.expect(rows.prefix(3).map(\.kindTitle) == ["完整域名", "域名后缀", "IP 网段"] &&
                      rows.prefix(3).map(\.kindSymbol) == ["globe", "text.magnifyingglass", "number"], "规则类型显示错误")
    try checks.expect(rows.prefix(4).map(\.scope) == ["全局", "本机", "客厅电视", absent] &&
                      rows.prefix(3).map(\.scopeSymbol) == ["globe.asia.australia", "laptopcomputer", "tv"], "适用设备名称或图标错误")
    func move(_ indexes: IndexSet, to destination: Int, expected: [Int]) throws {
        let moved = RulesViewModel.moving(rules, from: indexes, to: destination)
        try checks.expect(moved == expected.map { rules[$0] }, "规则移动位置错误：\(indexes) → \(destination)")
    }
    try move([3], to: 1, expected: [0, 3, 1, 2, 4])
    try move([1], to: 4, expected: [0, 2, 3, 1, 4])
    try move([0, 3], to: 2, expected: [1, 0, 3, 2, 4])
    try move([0, 2], to: rules.count, expected: [1, 3, 4, 0, 2])
    try move([1, 2], to: 2, expected: [0, 1, 2, 3, 4])
    try checks.expect(RulesViewModel.removing(rules, at: [1, 3]) == [rules[0], rules[2], rules[4]], "多选删除改变了剩余规则的顺序")
    return checks.count
}
