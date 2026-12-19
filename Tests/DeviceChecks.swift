import Foundation
import SwiftProtobuf

/// Synthetic snapshots only. No application, transport, clock or network is started.
@MainActor
func checkDeviceList() throws -> Int {
    var count = 0
    func expect(_ value: Bool, _ reason: String, line: Int = #line) throws {
        guard value else { throw Validation.message("DeviceChecks.swift:\(line) \(reason)") }
        count += 1
    }
    func traffic(_ ip: String, _ upload: Int64, _ download: Int64, _ tcp: Int64, _ udp: Int64) -> HP_Source {
        HP_Source.with {
            $0.source = ip
            $0.uploadBytes = upload
            $0.downloadBytes = download
            $0.tcpConnections = tcp
            $0.udpConnections = udp
        }
    }

    let tv = "00:aa:bb:00:00:01", phone = "00:cc:dd:00:00:02"
    let first6 = "02:00:00:00:00:03", second6 = "02:00:00:00:00:04"
    let reserved = "00:cc:dd:00:00:05", offline = "00:cc:dd:00:00:06"
    let v4 = "192.168.1.10", v6 = "2001:db8::ab"
    var settings = GatewaySettings()
    settings.devices = [
        tv: Policy(alias: "Screen 10", icon: "tv", managed: true, outbound: "media"),
        phone: Policy(alias: "Screen 2"),
        first6: Policy(managed: true),
        reserved: Policy(alias: "Printer", fixed: "192.168.1.20", managed: true),
        offline: Policy(alias: "Offline")
    ]
    let television = DeviceRecord(mac: "00-AA-BB-00-00-01", hostname: "LivingRoom", ipv4: v4,
                                  ipv6: [v6, "fe80::2"], lastSeen: 50, granted: true, seen4: true, seen6: true)
    let direct = DeviceRecord(mac: phone, ipv4: "192.168.1.2", lastSeen: 100, seen4: true)
    var devices = [
        television, direct,
        DeviceRecord(mac: tv, hostname: "obsolete", lastSeen: 2),
        DeviceRecord(mac: first6, ipv6: ["2001:db8::2"], lastSeen: 22, seen6: true),
        DeviceRecord(mac: second6, ipv6: ["2001:db8::10"], lastSeen: 22),
        DeviceRecord(mac: "not-a-device")
    ]
    var state = HP_Status()
    state.running = true
    state.ready = true
    state.ipv6Ready = true
    state.traffic.running = true
    state.traffic.tcpConnections = 9_999
    state.traffic.devices = [
        traffic(v4, 1_000, 3_000, 2, 1),
        traffic("2001:0DB8:0000:0000:0000:0000:0000:00AB", 4_000, 8_000, 4, 2),
        traffic("192.168.1.2", 500, 600, 10, 12),
        traffic("192.168.1.20", 500, 600, 10, 12),
        traffic("192.168.1.130", 50, 60, 10, 12),
        traffic("fe80::2", 50, 60, 90, 91)
    ]
    // Historical connection records are neither current counts nor rate samples.
    state.traffic.connections = [HP_Flow.with {
        $0.source = v4; $0.active = false; $0.network = "tcp"; $0.downloadBytes = 900_000_000
    }]
    let list = DevicesViewModel()
    func update(_ seconds: TimeInterval, connected: Bool = true) {
        list.update(devices: devices, settings: settings, status: state, connected: connected, at: seconds)
    }
    func row(_ mac: String) -> DevicesViewModel.Row? { list.rows.first { $0.mac == mac } }

    update(10)
    try expect(list.rows.map(\.mac) == [phone, tv, reserved, first6, second6, offline], "IP 数字排序或去重错误")
    try expect(list.totalCount == 6 && list.selectedMAC == phone, "首次选择错误")
    try expect(row(tv)?.record.hostname == "LivingRoom" && row(tv)?.name == "Screen 10", "旧记录覆盖设备名称")
    try expect(row(tv)?.policy.icon == "tv" && row(tv)?.summary == "media", "设备策略丢失")
    try expect(row(tv)?.tcp == 6 && row(tv)?.udp == 3, "双栈连接数未正确合并")
    try expect(row(tv)?.uploadRate == nil && row(tv)?.downloadRate == nil, "首个样本错误地显示速率")
    try expect(row(phone)?.tcp == nil && row(phone)?.udp == nil, "直连设备误用了旧计数")
    try expect(row(reserved)?.address == "192.168.1.20" && row(reserved)?.tcp == nil, "固定地址被当成在线设备")
    try expect(row(first6)?.summary.contains("IPv6") == true, "仅 IPv6 接管被当成没有流量")
    list.select("00AA.BB00.0001")
    try expect(list.selectedMAC == tv, "选择未规范化 MAC")
    list.sort = .name
    try expect(list.rows.filter { $0.name.hasPrefix("Screen") }.map(\.mac) == [phone, tv], "带数字名称排序不正确")
    list.sort = .lastSeen
    try expect(list.rows.prefix(4).map(\.mac) == [phone, tv, first6, second6], "最近活动或同时间排序错误")
    try expect(list.selectedMAC == tv, "重新排序改变了选中设备")
    list.filter = .direct
    try expect(list.rows.map(\.mac) == [phone, second6, offline] && list.selectedMAC == phone, "直连筛选或临时回退错误")
    list.filter = .managed
    try expect(list.rows.map(\.mac) == [tv, first6, reserved] && list.selectedMAC == tv, "接管筛选未恢复原设备")
    list.filter = .all
    list.query = "acme"
    try expect(list.rows.isEmpty && list.selected == nil, "无匹配时仍显示旧设备")
    list.select(nil)
    list.vendors = VendorIndex("00aabb\tAcme Display\n00ccdd\tExample Audio")
    try expect(list.rows.map(\.mac) == [tv] && list.selected?.vendor == "Acme Display", "厂商数据更新未重筛")
    for query in [" LIVINGroom ", "screen 10", v4, "2001:DB8::AB", "2001:db8:0:0:0:0:0:ab",
                  "00-AA-BB", "00aabb000001"] {
        list.query = query
        try expect(list.rows.map(\.mac) == [tv], "设备搜索未命中 \(query)")
    }
    list.query = "192.168.1.20"
    try expect(list.selectedMAC == reserved && list.totalCount == 6, "固定地址搜索或总数错误")
    list.query = ""
    try expect(list.selectedMAC == tv, "撤销搜索后没有恢复原选择")
    list.filter = .direct
    list.select(second6)
    list.filter = .all
    try expect(list.selectedMAC == second6, "筛选期间的主动选择未被保留")
    list.select(tv)

    state.traffic.devices[0].uploadBytes += 200
    state.traffic.devices[0].downloadBytes += 400
    state.traffic.devices[1].uploadBytes += 80
    state.traffic.devices[1].downloadBytes += 200
    update(12)
    try expect(list.selected?.uploadRate == 140 && list.selected?.downloadRate == 300, "双栈差值或采样间隔错误")
    try expect(row(phone)?.uploadRate == nil && row(reserved)?.downloadRate == nil, "无法测量的设备显示了速率")
    update(12)
    try expect(list.selected?.downloadRate == 300, "同一快照重绘产生虚假零速率")
    update(13)
    try expect(row(tv)?.uploadRate == 0 && row(tv)?.downloadRate == 0, "已测零速率应区别于未知")
    state.traffic.devices[0].uploadBytes = 1
    update(14)
    try expect(row(tv)?.uploadRate == nil && row(tv)?.downloadRate == nil, "计数重置产生错误速率")
    update(25)
    try expect(row(tv)?.downloadRate == nil, "长时间中断被误当作实时速率")
    state.revision += 1
    update(26)
    try expect(row(tv)?.downloadRate == nil, "配置变化时跨进程相减")
    update(27, connected: false)
    try expect(row(tv)?.summary == "状态未知" && row(tv)?.tcp == nil && row(tv)?.uploadRate == nil, "断开时显示了旧状态")
    update(28)
    try expect(row(tv)?.tcp == 6 && row(tv)?.downloadRate == nil, "重连未清除旧采样")
    state.traffic.running = false
    update(29)
    try expect(row(tv)?.tcp == nil && row(tv)?.summary == "代理状态未知", "代理已断开仍显示旧数据")
    state.traffic.running = true
    let all = state.traffic.devices
    state.traffic.devices = []
    update(30)
    try expect(row(tv)?.tcp == nil && row(tv)?.downloadRate == nil, "用历史连接代替缺失的计数")
    state.traffic.devices = all
    update(31)
    try expect(row(tv)?.downloadRate == nil, "缺失一拍后未重新采样")
    state.traffic.devices[0].tcpConnections = Int64.max
    update(32)
    try expect(row(tv)?.tcp == nil, "异常连接数溢出")
    state.traffic.devices = [traffic(v4, 100, 200, Int64.max, 1)]
    update(32.5)
    try expect(row(tv)?.tcp == nil && row(tv)?.udp == nil, "连接总数不可安全显示")

    // A lease handoff must never charge the previous tenant's counter delta
    // to the new one. Even a filtered-out direct device can claim an address.
    state.traffic.devices = [traffic(v4, 100, 200, 7, 1)]
    let moved = DeviceRecord(mac: phone, ipv4: v4, lastSeen: 101, granted: true, seen4: true)
    devices = [television, moved]
    list.filter = .managed
    update(33)
    try expect(row(tv)?.tcp == nil, "仅从可见设备判断 IP 归属")
    settings.devices[phone]?.managed = true
    devices = [moved]
    state.traffic.devices[0].uploadBytes = 50_000
    update(34)
    try expect(row(phone)?.tcp == nil && row(phone)?.uploadRate == nil, "地址接手时错误继承原流量")
    state.traffic.devices[0].uploadBytes += 25
    update(35)
    try expect(row(phone)?.tcp == 7 && row(phone)?.uploadRate == 25, "新设备没有按自己的基线计量")
    devices = [television]
    update(36)
    try expect(row(tv)?.tcp == nil && row(tv)?.downloadRate == nil, "直接换址时归属错误")
    var unconfirmed = television
    unconfirmed.seen4 = false
    devices = [unconfirmed]
    update(37)
    try expect(row(tv)?.tcp == nil, "仅能证实 IPv6 流量时错误计入 IPv4")
    return count
}
