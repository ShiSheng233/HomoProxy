import Foundation

/// Synthetic profiles only. No URL, node, subscription or service is contacted.
func checkPolicies() throws -> Int {
    struct Failure: Error, CustomStringConvertible { let description: String }
    var checks = 0
    func expect(_ ok: Bool, _ message: String, line: Int = #line) throws {
        guard ok else { throw Failure(description: "PolicyChecks.swift:\(line) \(message)") }
        checks += 1
    }
    func live(_ tag: String, _ type: String, _ chosen: String, _ candidates: [String] = []) -> HP_Group {
        var g = HP_Group()
        g.tag = tag
        g.type = type
        g.selected = chosen
        g.candidates = candidates
        return g
    }
    let text = """
    {
      "outbounds": [
        {"type":"direct","tag":"Direct"},
        {"type":"selector","tag":"Media","outbounds":["Auto","東京","Manual","Direct"],"default":"Manual"},
        {"type":"trojan","tag":"東京","server":"private.example.invalid","password":"fixtureSecret"},
        {"type":"http","tag":"Backup","username":"fixtureUser","password":"fixturePassword"},
        {"type":"urltest","tag":"Auto","outbounds":["Berlin","東京"],"url":"https://test.invalid/?token=fixture"},
        {"type":"vmess","tag":"Berlin","server":"192.0.2.1","uuid":"sensitiveIdentifier"},
        {"type":"selector","tag":"Manual","outbounds":["Direct","Berlin"]},
        {"type":"block","tag":"Deny"}
      ]
    }
    """
    let offline = PolicyViewModel(profile: text, source: .saved, selections: [:])
    try expect(offline.groups.map(\.tag) == ["Media", "Auto", "Manual"], "策略组顺序被改变")
    try expect(offline.groups.map(\.kind) == ["selector", "urltest", "selector"], "分组类型丢失")
    try expect(offline.standalone.map(\.tag) == ["Backup", "Deny"], "独立节点重复或遗漏")
    try expect(offline.standalone.allSatisfy { !$0.selected && $0.path.isEmpty }, "独立节点不应被标记为组内选择")
    let media = offline.groups[0]
    try expect(media.current == "Manual" && media.path == ["Manual", "Direct"], "默认策略路径错误")
    try expect(media.nodes.map(\.tag) == ["Auto", "東京", "Manual", "Direct"], "候选顺序没有遵循组配置")
    try expect(media.nodes.map(\.kind) == ["urltest", "trojan", "selector", "direct"], "候选协议类型错误")
    try expect(media.nodes.filter(\.selected).map(\.tag) == ["Manual"], "应只标记当前第一跳")
    try expect(media.nodes[2].path == ["Direct"] && media.nodes[1].path.isEmpty, "嵌套组和普通节点的路径混淆")
    try expect(offline.groups[2].current == "Direct", "没有默认项时应按 selector 的首个候选")
    try expect(offline.groups[1].current.isEmpty && offline.groups[1].path.isEmpty &&
               !offline.groups[1].nodes.contains(where: \.selected), "未知测速结果被猜成首个候选")
    try expect(offline.manualGroups.map(\.tag) == ["Media","Manual"] &&
               offline.manualGroups.map(\.selected) == ["Manual","Direct"], "停用期间应能预选有效的手动策略组")
    try expect(!offline.groups.contains(where: \.canReset), "没有手动选择时不应提供恢复入口")
    let manual = PolicyViewModel(profile: text, source: .saved, selections: ["Media": "Auto", "Auto": "Berlin"])
    try expect(manual.groups[0].path == ["Auto"] && manual.groups[1].current.isEmpty, "静态选择错误覆盖了自动测速")
    try expect(manual.groups.filter(\.canReset).map(\.tag) == ["Media"], "自动选择组不允许手动恢复或选择")
    let nested = PolicyViewModel(profile: text, source: .saved, selections: ["Manual": "Berlin"])
    try expect(nested.groups[0].path == ["Manual", "Berlin"], "离线手动选择未向上展开")
    try expect(nested.manualGroups.last?.selected == "Berlin" && nested.groups[2].nodes.last?.selected == true,
               "菜单和策略页没有显示同一预选节点")
    let running = PolicyViewModel(profile: text, source: .live([
        live("Manual", "selector", "Direct", ["Berlin","Direct"]),
        live("Auto", "urltest", "東京", ["東京", "Berlin"]),
        live("Media", "selector", "Auto", ["Direct", "Auto", "Manual", "東京"]),
        live("unknown", "selector", "untrusted.invalid")
    ]), selections: ["Media": "Direct", "Manual": "Berlin"])
    try expect(running.groups.map(\.current) == ["Auto", "東京", "Direct"], "实时选择未覆盖离线记录")
    try expect(running.groups[0].path == ["Auto", "東京"], "嵌套测速结果未更新")
    try expect(running.groups[0].nodes[0].path == ["東京"] && running.groups[0].nodes[0].selected, "嵌套候选未保留选择路径")
    try expect(running.groups[1].nodes.map(\.tag) == ["Berlin", "東京"], "实时状态错误地重排了候选")
    try expect(running.manualGroups.map(\.tag) == ["Media", "Manual"] &&
               running.manualGroups.first?.candidates == ["Auto","東京","Manual","Direct"], "菜单不得引入实时列表中的未知组或改变候选顺序")
    let old = PolicyViewModel(profile: text, source: .live([
        live("Auto", "urltest", "missing"),
        live("Media", "selector", "Direct", ["Auto"]),
        live("Manual", "urltest", "Berlin")
    ]), selections: ["Media": "removed"])
    try expect(old.groups.allSatisfy { !$0.canSelect && $0.current.isEmpty } && old.manualGroups.isEmpty,
               "旧节点、已变更的组类型或过期的手动记录进入了运行中配置")
    let valid = live("Manual", "selector", "Direct", ["Direct","Berlin"])
    let invalidReports: [[HP_Group]] = [
        [], [valid,valid],
        [live("Manual", "selector", "Direct")],
        [live("Manual", "selector", "Direct", ["Direct","removed"])],
        [live("Manual", "selector", "Direct", ["Direct","Direct"])],
        [live("Manual", "selector", "missing", ["Direct","Berlin"])],
        [live("Manual", "urltest", "Direct", ["Direct","Berlin"])]
    ]
    for reports in invalidReports {
        let unavailable = PolicyViewModel(profile: text, source: .live(reports), selections: ["Manual":"Berlin"])
        try expect(unavailable.manualGroups.isEmpty && !unavailable.groups.contains(where: \.canReset),
                   "实时状态丢失或过期时不应回退到离线预选")
    }

    try expect(running.filtered("   \n") == running, "空搜索不应改变列表")
    try expect(running.filtered(" mEdIa ").groups == [running.groups[0]], "命中组名应保留整组")
    try expect(running.filtered("vmESS").groups.map(\.tag) == ["Auto", "Manual"], "协议搜索遗漏了重复使用的候选")
    let tokyo = running.filtered("東京")
    try expect(tokyo.groups.map(\.tag) == ["Media", "Auto"] && tokyo.groups.allSatisfy { $0.nodes.count == 1 }, "节点搜索显示了无关候选")
    try expect(tokyo.groups[0].current == "Auto" && !tokyo.groups[0].nodes[0].selected &&
               tokyo.groups[1].nodes[0].selected, "隐藏已选节点后错误切换了策略")
    try expect(running.filtered("自动选择").groups.last?.nodes.count == 2, "无法按分组类型筛选")
    try expect(running.filtered("HTTP").standalone.map(\.tag) == ["Backup"], "独立节点的类型无法搜索")
    try expect(running.filtered("missing").groups.isEmpty && running.filtered("missing").standalone.isEmpty, "未命中时仍显示节点")
    let publicFields = String(reflecting: running)
    for token in ["fixtureSecret", "fixturePassword", "fixtureUser", "sensitiveIdentifier", "private.example.invalid",
                  "192.0.2.1", "https://", "untrusted.invalid"] {
        let match = running.filtered(token)
        try expect(!publicFields.contains(token) && match.groups.isEmpty && match.standalone.isEmpty, "策略投影泄露了私有配置")
    }

    let loop = PolicyViewModel(profile: """
    {"outbounds":[
        {"type":"selector","tag":"A","outbounds":["B","B"]},
        {"type":"selector","tag":"B","outbounds":["A"]},
        {"type":"selector","tag":"Self","outbounds":["Self"]},
        {"type":"selector","tag":"Missing","outbounds":["removed"]},
        {"type":"unknown","tag":"unsupported"},
        {"type":"direct","tag":"https://example.invalid/token"},
        {"type":"direct","tag":"safe"}]}
    """, source: .saved, selections: [:])
    try expect(loop.groups.map(\.path) == [["B"], ["A"], [], []], "循环或自引用未在重复前停止")
    try expect(loop.groups[0].nodes.count == 1 && loop.groups[3].nodes.isEmpty, "重复或不存在的成员未排除")
    try expect(loop.standalone.map(\.tag) == ["safe"], "未允许的类型或包含连接地址的标签误入预览")
    try expect(loop.manualGroups.isEmpty, "循环、自引用、无效成员不应成为可切换选项")
    let absentDefault = PolicyViewModel(profile: """
    {"outbounds":[{"type":"direct","tag":"d"},
    {"type":"selector","tag":"invalid","outbounds":["d"],"default":"unknown"},
    {"type":"selector","tag":"parent","outbounds":["invalid","d"]}]}
    """, source: .saved, selections: [:])
    try expect(absentDefault.manualGroups.isEmpty, "无效的默认值不得通过嵌套组获得预选资格")
    for invalid in ["", "{}", "not json", String(repeating: " ", count: 2_097_152) + text,
                    #"{"outbounds":[{"type":"direct","tag":"A"},{"type":"block","tag":"A"}]}"#] {
        let blank = PolicyViewModel(profile: invalid, source: .live([live("Media", "selector", "A")]), selections: [:])
        try expect(blank.groups.isEmpty && blank.standalone.isEmpty, "无效数据不应生成可切换的卡片")
    }
    let chain = (0..<256).map { i in
        #"{"type":"selector","tag":"G\#(i)","outbounds":["G\#((i + 1) % 256)"]}"#
    }.joined(separator: ",")
    let deep = PolicyViewModel(profile: #"{"outbounds":[\#(chain)]}"#, source: .saved, selections: [:])
    try expect(deep.groups.count == 256 && deep.groups.first?.current == "G1" &&
               deep.groups.allSatisfy { $0.path.count <= 64 && !$0.path.contains($0.tag) }, "过深的引用链没有受控停止")
    try expect(deep.manualGroups.isEmpty, "长循环不应提供切换操作")

    let recovering = MenuViewModel(connected:true,running:false,ready:false,dhcp:true,tunnel:false,
                                   fault:"网口不可用",desiredRunning:true,needsApply:true)
    try expect(recovering.gatewayTitle == "停止并取消恢复" && recovering.dhcpAllowed &&
               recovering.dhcpTitle == "暂停 DHCP", "恢复等待中应能停止服务或暂停 DHCP")
    for connected in [false,true] {
        for running in [false,true] {
            for ready in [false,true] {
                for pending in [false,true] {
                    for enabled in [false,true] {
                        let menu = MenuViewModel(connected:connected,running:running,ready:ready,dhcp:enabled,
                                                 tunnel:false,fault:"",needsApply:pending)
                        try expect(menu.dhcpAllowed == (connected && (enabled || (ready && running && !pending))),
                                   "DHCP 暂停与启用的可用条件不正确")
                    }
                }
            }
        }
    }
    return checks
}
