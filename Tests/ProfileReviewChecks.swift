import Foundation

func checkProfileReview() throws -> Int {
    typealias Object = [String: Any]
    var count = 0
    func expect(_ ok: Bool, _ message: String, line: Int = #line) throws {
        guard ok else { throw Validation.message("ProfileReviewChecks.swift \(line) \(message)") }
        count += 1
    }
    func decoded(_ json: String) throws -> Object {
        guard let root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object else {
            throw Validation.message("有效配置不是 JSON 对象。")
        }
        return root
    }
    func reject(_ input: String, line: Int = #line) throws {
        do { _ = try ProxyProfile(input) }
        catch let Validation.message(message) {
            try expect(!message.contains("PrivateMarker"), "异常包含用户内容", line: line)
            return
        }
        throw Validation.message("ProfileReviewChecks.swift \(line) 无效配置未被阻断")
    }
    let original = #"""
    {
      // 🏡 保留原文
      "log":{"output":"/tmp/PrivateMarker"},
      "ntp":{"enabled":true},
      "inbounds":[{"type":"tun","tag":"原入口"},{"type":"mixed","tag":"旧混合入口"}],
      "outbounds":[{"type":"direct","bind_interface":"utun10"},{"type":"vless","tag":"上海"}],
      "route":{
        "auto_detect_interface":true,
        "rules":[{"inbound":"原入口","outbound":"上海"}],
        "default_interface":"en9",
        "final":"0",
      },
      "services":[], "experimental":{}, "certificate_providers":[], "http_clients":[], "network_namespaces":[],
    }
    """#
    let review = try ProfileReview(original)
    let profile = try ProxyProfile(original)
    try expect(profile.json.utf8.elementsEqual(original.utf8), "原文被改写")
    try expect(profile.effectiveJSON == review.effectiveJSON, "应用内容和预览不一致")
    try expect(profile.tags == ["0", "上海"], "缺省出口序号错误")
    try expect(profile.accessSummary == nil, "普通 TUN 规则误报端点访问")
    try expect(!review.notes.contains(where: \.blocking), "受管选项被误拒绝")
    let effective = try decoded(profile.effectiveJSON)
    try expect(Set(effective.keys) == ["outbounds", "route", "http_clients"], "受管顶层字段没有正确剔除")
    let http = try ProxyProfile(#"{"http_clients":[{"tag":"rules","bind_interface":"utun10","engine":"go"}],"route":{"default_http_client":"rules","rule_set":[{"type":"remote","tag":"sites","url":"https://example.invalid/set.srs","format":"binary","http_client":"rules"}]}}"#, fileRouting: true)
    let clientDocument = try decoded(http.effectiveJSON)
    let remoteRoute = clientDocument["route"] as? Object
    try expect((clientDocument["http_clients"] as? [Object])?.first?["tag"] as? String == "rules" &&
               remoteRoute?["default_http_client"] as? String == "rules" &&
               (remoteRoute?["rule_set"] as? [Object])?.first?["http_client"] as? String == "rules" &&
               !http.effectiveJSON.contains("utun10"), "HTTP 客户端引用丢失或保留了主机绑定")
    let route = effective["route"] as? Object
    try expect(route?["auto_detect_interface"] == nil && route?["default_interface"] == nil, "错误网口进入了运行配置")
    try expect(route?["final"] as? String == "0", "丢失原生默认出口")
    try expect((route?["rules"] as? [Object])?.first?["inbound"] as? String == "tun-in", "原始 TUN 标签未映射")
    try expect((effective["outbounds"] as? [Object])?.first?["bind_interface"] == nil, "出站网口没有交给应用管理")
    try expect(!profile.effectiveJSON.contains("PrivateMarker"), "导入的日志路径未移除")
    guard let entry = review.notes.first(where: { $0.path == "inbounds" }),
          let routeNote = review.notes.first(where: { $0.path == "route" }) else {
        throw Validation.message("缺少入口或路由标记。")
    }
    let text = original as NSString
    try expect(text.substring(with: entry.range).hasPrefix(#""inbounds":["#), "入口高亮缺少键名")
    try expect(text.substring(with: entry.range).hasSuffix("]"), "入口高亮包含逗号或丢失值")
    try expect(text.substring(with: routeNote.range).contains(#""final":"0""#) && routeNote.locked, "默认路由应整段锁定")
    let fileMode = try ProfileReview(original, fileRouting: true)
    try expect(!fileMode.notes.contains(where: { $0.path == "route" }), "文件路由下整段仍只读")
    try expect(fileMode.notes.contains(where: { $0.path == "route.default_interface" && $0.locked }), "文件路由不应释放网口设置")
    try expect(fileMode.effectiveJSON == review.effectiveJSON, "编辑模式误改原生路由")
    let modeOptions = #"{"outbounds":[{"type":"direct"}],"route":{"find_neighbor":true,"default_network_type":"wifi","default_fallback_network_type":"ethernet","default_fallback_delay":"1s"}}"#
    try expect(try ProfileReview(modeOptions, fileRouting: true).effectiveJSON == modeOptions, "文件路由未保留允许的原生选项")
    try expect((try decoded(ProfileReview(modeOptions).effectiveJSON)["route"] as? Object)?.isEmpty == true, "默认模式未接管寻址选项")

    let untouched = #"{"outbounds":[{"type":"future","tag":"d","custom":18446744073709551615}],"route":{"rules":[{"new_rule":"keep"}]},"future":-0.123400E+5}"#
    let preserved = try ProfileReview(untouched)
    try expect(preserved.effectiveJSON == untouched, "未知字段、顺序或数值被改写")
    let edited = try ProfileReview(#"{"log":{},"outbounds":[{"type":"future","id":18446744073709551615,"z":-0.00300e-10}],"route":{"find_neighbor":true,"default_mark":44,},"ntp":{}}"#)
    try expect(edited.effectiveJSON.contains(#""id":18446744073709551615,"z":-0.00300e-10"#), "清理时数字精度变化")
    try expect((try decoded(edited.effectiveJSON)["route"] as? Object)?.isEmpty == true, "连续删除后逗号错误")
    let managed = [#""inbounds":[]"#, #""ntp":{}"#, #""network_namespaces":[]"#]
    for left in 0...managed.count {
        for right in 0...(managed.count - left) {
            let pieces = Array(managed.prefix(left)) + [#""outbounds":[{"type":"direct"}]"#] + Array(managed.suffix(right))
            let document = try ProfileReview("{" + pieces.joined(separator: " /*x*/, \n") + ",}")
            try expect(try decoded(document.effectiveJSON).count == 1, "删除首项、中间项或末项后 JSON 无效")
        }
    }

    let endpoint = #"""
    {"endpoints":[
      {"type":"wireguard","tag":"wg","system":true,"listen_port":0,"mtu":1350,"private_key":"PrivateMarker"},
      {"type":"tailscale","auth_key":"PrivateMarker","system_interface":true,"system_interface_name":"utun0",
       "system_interface_mtu":1400,"listen_port":41641,"relay_server_port":0,"relay_server_static_endpoints":[],
       "ssh_server":{"enabled":true},"state_directory":"PrivateMarker","taildrop_directory":"PrivateMarker",
       "advertise_routes":["192.168.40.0/24","fd12:3456::/64"],"advertise_exit_node":true}
    ]}
    """#
    let assessed = try ProfileReview(endpoint)
    let endpoints = try decoded(assessed.effectiveJSON)["endpoints"] as? [Object]
    try expect(assessed.tags == ["wg", "1", "direct"], "端点缺省名称或直连出口错误")
    try expect(assessed.notes.contains { $0.path == "endpoints" && $0.informational && !$0.locked }, "未指定默认出口的端点需要提示默认直连")
    try expect(endpoints?.count == 2 && endpoints?[0]["private_key"] as? String == "PrivateMarker", "丢失原生 WireGuard 字段")
    try expect(endpoints?[0]["listen_port"] as? Int == 0 && endpoints?[0]["mtu"] as? Int == 1350, "合法监听缺省值或 MTU 被移除")
    try expect(endpoints?[0]["system"] == nil, "未剔除 WireGuard 系统网卡")
    for key in ["system_interface", "system_interface_name", "system_interface_mtu", "listen_port", "relay_server_port",
                "relay_server_static_endpoints", "ssh_server", "state_directory", "taildrop_directory"] {
        try expect(endpoints?[1][key] == nil && assessed.notes.contains(where: { $0.path == "endpoints[1]." + key && $0.locked }),
                   "未同步标出和清理端点受管字段")
    }
    try expect((endpoints?[1]["advertise_routes"] as? [String])?.count == 2 &&
               endpoints?[1]["advertise_exit_node"] as? Bool == true, "不应删除端点发布设置")
    let summary = assessed.accessSummary ?? ""
    try expect(summary.contains("192.168.40.0/24") && summary.contains("fd12:3456::/64") && summary.contains("出口节点"), "端点访问确认遗漏网段或出口")
    try expect(!summary.contains("PrivateMarker"), "访问确认泄露了密钥或目录")
    let combined = #"""
    {"inbounds":[{"type":"tun"}],"outbounds":[{"type":"direct","tag":"d"}],
     "endpoints":[{"type":"tailscale","tag":"ts"}],
     "dns":{"rules":[{"inbound":["0"],"server":"s"}]},
     "route":{"final":"ts","rules":[{"type":"logical","rules":[{"inbound":["ts","0"]}],"outbound":"d"}]}}
    """#
    let active = try ProxyProfile(combined)
    try expect(active.tags == ["d", "ts"], "出站和端点未共享名称空间")
    try expect(active.accessSummary?.contains("允许按规则主动连接") == true, "逻辑规则下的端点入站缺少确认")
    try expect(active.effectiveJSON.contains(#""inbound":["ts","tun-in"]"#), "端点和 TUN 混合条件映射错误")
    try expect(active.effectiveJSON.contains(#""inbound":["tun-in"]"#), "DNS 规则入口映射错误")
    let dnsRule = try ProfileReview(#"{"endpoints":[{"type":"tailscale","tag":"tail"}],"dns":{"rules":[{"inbound":"tail","server":"dns"}]}}"#)
    try expect(dnsRule.accessSummary != nil, "DNS 规则的端点入站缺少确认")
    let dnsServer = try ProfileReview(#"{"endpoints":[{"type":"tailscale","tag":"tail"}],"dns":{"servers":[{"type":"tailscale","endpoint":"tail"}]}}"#)
    try expect(dnsServer.accessSummary == nil, "使用端点 DNS 不应开放入站")
    let harmless = try ProxyProfile(#"{"endpoints":[{"type":"tailscale","advertise_routes":[],"advertise_exit_node":false}],"route":{"final":"0"}}"#)
    try expect(harmless.tags == ["0"] && harmless.accessSummary == nil, "没有开放访问时不应请求授权")
    let hidden = try ProfileReview(#"{"endpoints":[{"type":"tailscale","tag":"https://PrivateMarker","advertise_exit_node":true,"advertise_routes":["PrivateMarker"]}]}"#)
    try expect(hidden.accessSummary != nil && !hidden.accessSummary!.contains("PrivateMarker"), "访问确认回显了非网段内容")

    let transport = #"{"outbounds":[{"type":"vmess","transport":{"type":"ws","path":"/path","headers":{"private_key_path":"x","bind_interface":"y"}}}],"dns":{"servers":[{"type":"https","path":"/dns-query"},{"type":"hosts","predefined":{"path":"192.0.2.1"}}]}}"#
    try expect(try ProxyProfile(transport).effectiveJSON == transport, "误删了 HTTP 路径、请求头或 Hosts 映射")
    let path = #"{"outbounds":[{"type":"socks","tls":{"certificate_path":"/PrivateMarker"}}]}"#
    let file = try ProfileReview(path)
    try expect(file.notes.first?.path == "outbounds[0].tls.certificate_path" && file.notes.first?.blocking == true, "证书文件未精确标记")
    try expect(file.effectiveJSON == path, "不能静默丢弃证书选项")
    try reject(path)
    try reject(#"{"outbounds":[{"type":"direct"}],"endpoints":[{"type":"wireguard","tag":""}]}"#)
    try reject(#"{"outbounds":[{"type":"direct","tag":"a"},{"type":"direct","tag":"a"}]}"#)
    try reject(#"{"inbounds":[{"type":"mixed","tag":"m"}],"outbounds":[{"type":"direct"}],"route":{"rules":[{"inbound":"m"}]}}"#)
    try reject(#"{"outbounds":[{"type":"direct"}],"route":{"rules":[{"inbound":["tun-in","PrivateMarker"]}]}}"#)
    try reject(#"{"outbounds":[{"type":"direct","PrivateMarker_path":"PrivateMarker"}]}"#)
    for local in ["{}", #"{"outbounds":[]}"#, #"{"endpoints":[]}"#, #"{"route":{"final":"direct"}}"#, #"{"route":{"final":""}}"#,
                  #"{"dns":{"servers":[{"type":"local"}]}}"#] {
        let fallback = try ProxyProfile(local)
        try expect(fallback.tags == ["direct"] && fallback.effectiveJSON == local, "缺省直连不应更改原生配置")
    }
    try reject(#"{"endpoints":[{"type":"tailscale","tag":"direct"}]}"#)
    try expect(try ProxyProfile(#"{"endpoints":[{"type":"tailscale","tag":"direct"}],"route":{"final":"direct"}}"#).tags == ["direct"],
               "显式指定端点时不应重复生成直连")
    for empty in ["{}", #"{"status":"ok"}"#, #"{"route":{},"dns":{}}"#, #"{"outbounds":[],"endpoints":[]}"#, #"{"outbounds":["error"]}"#,
                  #"{"route":{"auto_detect_interface":true,"rules":[]}}"#, #"{"dns":{"servers":[],"rules":[],"final":""}}"#] {
        try expect((try? ProfileReview.validateSubscription(empty)) == nil, "空订阅覆盖了现有配置")
    }
    for supplied in [original, endpoint, #"{"route":{"final":"direct"}}"#, #"{"dns":{"servers":[{"type":"local"}]}}"#] {
        try ProfileReview.validateSubscription(supplied)
        count += 1
    }
    let inactive = #"{"outbounds":[{"type":"direct","bind_interface":"","inet4_bind_address":"","inet6_bind_address":null,"netns":"","protect_path":"","plugin":"","plugin_opts":"","routing_mark":0,"override_port":0,"override_address":"","network_strategy":null,"fallback_network_type":[],"bind_address_no_port":false,"tcp_multi_path":false,"kernel_tx":false,"kernel_rx":false,"engine":""}]}"#
    try expect(try ProxyProfile(inactive).effectiveJSON == inactive, "已明确停用的字段不应被改写或拒绝")
    let nativeApple = #"{"outbounds":[{"type":"http","tls":{"engine":"apple"}}]}"#
    try expect(try ProxyProfile(nativeApple).effectiveJSON == nativeApple, "原生 Apple TLS 设置意外被改写")
    try reject(#"{"outbounds":[{"type":"http","tls":{"engine":"windows"}}]}"#)
    try reject(#"{"outbounds":[{"type":"http","tls":{"kernel_tx":true}}]}"#)
    try reject(#"{"endpoints":[{"tag":"PrivateMarker"}]}"#)
    try reject(#"{"endpoints":[{"type":"tailscale","tag":"tun-in"}]}"#)
    try reject(#"{"outbounds":[{"type":"direct","tag":3}]}"#)
    try reject("[]")

    var settings = GatewaySettings()
    settings.devices["00:11:22:33:44:55"] = Policy(outbound: "missing")
    settings.rules = [RoutingRule(outbound: "missing")]
    try expect((try? profile.validateReferences(settings)) == nil, "应用规则模式未检查缺失出口")
    let native = try ProxyProfile(original, fileRouting: true)
    try native.validateReferences(settings)
    count += 1
    settings.selections["missing"] = "上海"
    try expect((try? native.validateReferences(settings)) == nil, "文件路由仍须验证手动组")
    settings.selections = ["上海": "missing"]
    try expect((try? native.validateReferences(settings)) == nil, "文件路由仍须验证手选节点")

    let locks = review.notes.filter(\.locked)
    func move(_ range: NSRange, _ size: Int) -> [ProfileReview.Note]? {
        ProfileReview.shiftedLocks(locks, ranges: [range], lengths: [size], size: text.length)
    }
    let inside = NSRange(location: routeNote.range.location + 2, length: 0)
    try expect(move(inside, 1) == nil, "允许在只读路由内插入")
    try expect(move(entry.range, 0) == nil, "允许删除受管入口")
    try expect(move(NSRange(location: entry.range.location - 1, length: 3), 10) == nil, "允许跨只读边界粘贴")
    try expect(move(NSRange(location: NSMaxRange(entry.range), length: 0), 1) != nil, "字段后的普通编辑被拒绝")
    let translated = move(NSRange(location: 1, length: 0), 2)
    try expect(translated?.first?.range.location == locks[0].range.location + 2, "输入 emoji 后只读位置没有移动")
    let multiple = ProfileReview.shiftedLocks(locks, ranges: [NSRange(location: 0, length: 0), inside],
                                              lengths: [3, 2], size: text.length)
    try expect(multiple == nil, "多光标编辑绕过只读保护")

    var editor = ProfileReview.Editing()
    editor.replace(with: original)
    try expect(editor.install(review), "未初始化只读字段")
    let title = text.range(of: "上海")
    let entire = NSRange(location: 0, length: text.length)
    let forbidden = text.replacingCharacters(in: text.range(of: "原入口"), with: "新入口")
    try expect(editor.propose([title], replacements: ["北京"], wholeSelected: false), "普通出口无法编辑")
    if case .refused = editor.record(forbidden) { count += 1 }
    else { throw Validation.message("等长的旧预检意外放行只读字段") }
    try expect(editor.text == original, "拒绝编辑后原文丢失")
    try expect(editor.propose([entire], replacements: [endpoint], wholeSelected: true), "禁止了明确的整份配置替换")
    if case .refused = editor.record(forbidden) { count += 1 }
    else { throw Validation.message("未执行的全选粘贴被撤销操作复用") }
    try expect(!editor.propose([entire], replacements: [endpoint], wholeSelected: false), "非全选时允许替换只读段")

    // A marked-text sequence can change length several times before the
    // delegate sees the committed characters. None may move a lock into a key.
    for word in ["shang", "shanghai", "上海🦊", "上海"] {
        let next = text.replacingCharacters(in: title, with: word)
        try expect(editor.record(next) == .changed, "中文输入或正常撤销被误拒绝")
        guard let current = editor.locks.first(where: { $0.path == "route" }) else {
            throw Validation.message("输入中只读路由丢失")
        }
        try expect((next as NSString).substring(with: current.range) == text.substring(with: routeNote.range), "中文输入后锁定了错误区间")
    }
    editor.switchMode(fileRouting: true)
    try expect(editor.install(fileMode), "切换到文件路由后保留了不该保留的限制")
    let final = text.range(of: #""final":"0""#)
    let unfinished = text.replacingCharacters(in: final, with: #""final": "#)
    try expect(editor.propose([final], replacements: [#""final": "#], wholeSelected: false), "文件路由不允许修改原生规则")
    try expect(editor.record(unfinished) == .changed && (try? ProfileReview(unfinished)) == nil, "未保留输入中的非法 JSON")
    editor.switchMode(fileRouting: false)
    try expect(!editor.propose([inside], replacements: ["a"], wholeSelected: false), "语法错误时关闭文件路由未重新上锁")
    try expect(editor.text == unfinished, "重新上锁丢失未完成的文本")
    if case .refused = editor.record(original) { count += 1 }
    else { throw Validation.message("撤销绕过刚关闭的文件路由") }
    editor.switchMode(fileRouting: true)
    try expect(editor.record(original) == .changed && editor.install(fileMode), "恢复文件路由后无法继续编辑")
    editor.switchMode(fileRouting: false)
    try expect(editor.install(review), "正常关闭文件路由失败")
    try expect(editor.propose([entire], replacements: [endpoint], wholeSelected: true), "全选拒绝")
    try expect(editor.record(endpoint) == .replaced && editor.locks.isEmpty, "新配置继承了旧配置的标记")
    try expect(editor.install(assessed) && editor.locks.contains(where: { $0.path == "endpoints[0].system" }), "整份替换后未重新上锁")

    let wrapped = #"{"outbounds":[{"type":"direct"}], "inbounds":[]}"#
    editor.replace(with: wrapped)
    try expect(editor.install(try ProfileReview(wrapped)), "原始入口未受保护")
    let boundary = (wrapped as NSString).range(of: ", ")
    let opening = NSRange(location: boundary.location, length: 0)
    let closing = NSRange(location: wrapped.utf16.count - 1, length: 0)
    try expect(editor.propose([opening, closing], replacements: ["/*","*/"], wholeSelected: false), "边界外的编辑被错误拒绝")
    let commented = #"{"outbounds":[{"type":"direct"}]/*, "inbounds":[]*/}"#
    try expect(editor.record(commented) == .changed, "编辑注释时丢失原文")
    try expect(!editor.install(try ProfileReview(commented)) && !editor.locks.isEmpty, "在受管字段两端添加注释绕过锁定")
    return count
}
