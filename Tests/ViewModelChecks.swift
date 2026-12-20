import Foundation
import SwiftProtobuf

// Command-line checks. No AppKit startup, SMAppService access, socket
// discovery, timers, profile downloads, or real network extension sessions.
private actor RecordingGateway: GatewayTransport {
    private var state: HP_Status
    private let failedChanges: Set<Int>
    private var onApply: (@Sendable () async -> Void)?
    private var appliedProfile: String?
    private var localAvailable = true
    private(set) var calls: [String] = []
    private(set) var changes: [HP_Change] = []
    private(set) var actions: [HP_Action] = []

    init(failedChanges: Set<Int> = []) {
        state = HP_Status.with { $0.revision = 10 }
        self.failedChanges = failedChanges
    }

    func duringApply(_ block: @Sendable @escaping () async -> Void) { onApply = block }

    func changeLink(_ epoch: String, dns6: String = "", available: Bool = true) -> HP_Status {
        state.linkEpoch = epoch
        state.dns6 = dns6
        state.running = !dns6.isEmpty
        state.ready = state.running
        localAvailable = available
        return state
    }

    func status() async throws -> HP_Status {
        calls.append("status")
        return state
    }

    func watch(_ receive: @Sendable @escaping (HP_Status) async -> Void) async throws {
        throw CancellationError()
    }

    func apply(_ change: HP_Change) async throws -> HP_Status {
        calls.append("apply")
        changes.append(change)
        guard change.revision == state.revision, !failedChanges.contains(changes.count) else {
            throw Validation.message("模拟网关拒绝配置")
        }
        if let update = onApply {
            onApply = nil
            await update()
        }
        // Match Server.Apply: an identical profile and settings return the
        // existing revision, even when physical addresses have changed.
        if state.hasConfig && state.config == change.config && appliedProfile == change.singBox &&
            state.fileRouting == change.fileRouting { return state }
        state.fileRouting = change.fileRouting
        appliedProfile = change.singBox
        state.config = change.config
        state.revision += 1
        return state
    }

    func action(_ value: HP_Action) async throws -> HP_Status {
        calls.append("action")
        actions.append(value)
        guard value.revision == state.revision else { throw Validation.message("模拟版本冲突") }
        switch value.operation {
        case .start:
            state.running = true
            state.ready = true
        case .stop:
            state.running = false
            state.ready = false
            state.dhcpEnabled = false
        case .enableDhcp:
            guard value.confirmed else { throw Validation.message("尚未确认原 DHCP 已关闭") }
            state.dhcpEnabled = true
        case .pauseDhcp:
            state.dhcpEnabled = false
        default:
            throw Validation.message("不支持的操作")
        }
        state.revision += 1
        return state
    }

    func local() async throws -> HP_LocalSettings {
        calls.append("local")
        guard localAvailable else { throw Validation.message("模拟网卡已移除") }
        var settings = HP_LocalSettings()
        settings.config = "local-\(state.revision)"
        settings.lan = "\(state.config.host)/\(state.config.prefix)"
        if !state.dns6.isEmpty { settings.lanIpv6 = [state.dns6 + "/128"] }
        settings.revision = state.revision
        return settings
    }
}

@MainActor
private final class RecordingProxy: LocalProxy {
    var connected = false
    var title: String { connected ? "模拟已连接" : "模拟未连接" }
    var failedReloads: Set<Int> = []
    var duringStart: (@MainActor () async -> Void)?
    private(set) var starts: [HP_LocalSettings] = []
    private(set) var reloads: [HP_LocalSettings] = []
    private(set) var stops = 0

    func start(_ config: HP_LocalSettings) async throws {
        starts.append(config)
        if let update = duringStart {
            duringStart = nil
            await update()
        }
        connected = true
    }
    func reload(_ config: HP_LocalSettings) async throws {
        reloads.append(config)
        if failedReloads.contains(reloads.count) { throw Validation.message("模拟本机更新失败") }
    }
    func stop() { stops += 1; connected = false }

}

private final class MemoryWorkspace: WorkspaceStore {
    var value: Workspace
    var failSave = false
    private(set) var attempts = 0

    init(_ value: Workspace) { self.value = value }
    func load() throws -> Workspace { value }
    func save(_ next: Workspace) throws {
        attempts += 1
        if failSave { throw Validation.message("模拟文件写入失败") }
        value = next
    }
}

@MainActor
private struct Household {
    let gateway: RecordingGateway
    let proxy: RecordingProxy
    let store: MemoryWorkspace
    let model: HomeViewModel

    init(_ value: Workspace, failedChanges: Set<Int> = []) {
        gateway = RecordingGateway(failedChanges: failedChanges)
        proxy = RecordingProxy()
        store = MemoryWorkspace(value)
        model = HomeViewModel(gateway: gateway, store: store, tunnel: proxy)
    }
}

@main
@MainActor
enum ViewModelChecks {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }
    private static var count = 0
    private static let television = "02:00:00:00:00:01"
    private static let laptop = "02:00:00:00:00:02"
    private static let saved = "02:00:00:00:00:03"
    private static let subscription = "https://profiles.example.invalid/path?token=fixture"
    private static let profile = """
    {
      "dns":{"servers":[{"type":"udp","tag":"resolver","server":"192.0.2.1"}]},
      "outbounds":[
        {"type":"direct","tag":"direct"},
        {"type":"socks","tag":"studio","server":"192.0.2.100","server_port":1080},
        {"type":"selector","tag":"family","outbounds":["direct","studio"]}
      ],
      "route":{"final":"family"}
    }
    """

    private static func expect(_ ok: Bool, _ reason: String, line: Int = #line) throws {
        guard ok else { throw Failure(description: "ViewModelChecks.swift:\(line) \(reason)") }
        count += 1
    }

    private static func rejects(_ reason: String, _ work: @MainActor () async throws -> Void) async throws {
        do { try await work() }
        catch { count += 1; return }
        throw Failure(description: reason)
    }

    private static func configured() -> Workspace {
        var w = Workspace()
        w.profile = profile
        w.settings = GatewaySettings(
            port: "en8", host: "192.168.60.2", prefix: 23, router: "192.168.60.1",
            vm: "192.168.60.3", dns: "192.168.60.1", first: "192.168.60.32",
            last: "192.168.61.220", excluded: ["192.168.60.55", "192.168.60.60"],
            leaseHours: 36, ipv6: true,
            devices: [
                television: Policy(alias: "客厅电视", icon: "tv", fixed: "192.168.60.88", managed: true, outbound: "family"),
                saved: Policy(alias: "书房", fixed: "192.168.61.100")
            ],
            rules: [
                RoutingRule(mac: television, kind: "domain_suffix", value: "example.invalid", outbound: "studio"),
                RoutingRule(kind: "ip_cidr", value: "192.0.2.0/24", outbound: "direct")
            ],
            selections: ["family": "studio"])
        return w
    }

    private static func transportMapping() throws {
        let settings = try configured().settings.validated()
        let data = try settings.wire.serializedData()
        let config = try HP_Settings(serializedBytes: data)
        try expect(config.port == "en8" && config.host == "192.168.60.2" && config.prefix == 23, "网口或网段丢失")
        try expect(config.vm == "192.168.60.3" && config.router == "192.168.60.1" && config.dns == settings.dns, "网关地址映射错误")
        try expect(config.first == settings.first && config.last == settings.last && config.leaseHours == 36, "租约范围丢失")
        try expect(config.excluded == settings.excluded && config.ipv6, "地址排除或 IPv6 丢失")
        try expect(config.devices.count == 2 && config.devices[television]?.managed == true, "设备接管标记丢失")
        try expect(config.devices[television]?.alias == "客厅电视" && config.devices[television]?.icon == "tv", "设备标签丢失")
        try expect(config.devices[television]?.fixed == "192.168.60.88" && config.devices[television]?.outbound == "family", "固定地址或出口丢失")
        try expect(config.devices[saved]?.managed == false && config.devices[saved]?.outbound == "", "直连设备被更改")
        try expect(config.rules.map(\.outbound) == ["studio", "direct"] && config.rules.map(\.mac) == [television, ""], "规则顺序或作用范围变更")
        try expect(config.rules.map(\.kind) == ["domain_suffix", "ip_cidr"] && config.rules.map(\.value) == ["example.invalid", "192.0.2.0/24"], "规则内容丢失")
        try expect(config.selections == ["family": "studio"], "手动选择丢失")
        var changed = settings
        changed.ipv6 = false
        changed.rules = []
        changed.selections = [:]
        let cleared = try HP_Settings(serializedBytes: changed.wire.serializedData())
        try expect(!cleared.ipv6 && cleared.rules.isEmpty && cleared.selections.isEmpty, "已清除的设置仍然生效")
    }

    private static func profileStorage() throws {
        let fm = FileManager.default
        let temporary = fm.temporaryDirectory.appendingPathComponent("HomoProxy-Checks-\(UUID().uuidString)", isDirectory: true)
        let store = ProfileStore(directory: temporary)
        defer { try? fm.removeItem(at: temporary) }
        try expect(try store.load() == Workspace(), "首次读取应返回默认配置")
        try expect(!fm.fileExists(atPath: store.file.path), "首次读取不应写文件")
        var original = configured()
        original.previousProfile = ProxyProfile.direct
        original.autoUpdate = true
        original.updated = Date(timeIntervalSince1970: 1_700_000_000)
        original.subscription = subscription
        try store.save(original)
        try expect(try store.load() == original, "保存后未完整恢复配置")
        func mode(_ url: URL) throws -> Int {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }
        try expect(try mode(temporary) == 0o700, "配置目录可被其他用户访问")
        try expect(try mode(store.file) == 0o600, "首次配置写入权限错误")
        var revision = original
        revision.settings.leaseHours = 48
        try store.save(revision)
        try expect(try store.load() == revision, "再次保存没有替换旧配置")
        try expect(try mode(store.file) == 0o600, "更新后配置文件权限被放宽")
        let invalid = Data("invalid-fixture".utf8)
        try invalid.write(to: store.file)
        let model = HomeViewModel(gateway: RecordingGateway(), store: store, tunnel: RecordingProxy())
        try expect(!model.startupIssue.isEmpty && model.workspace == Workspace(), "损坏配置应有可见提示")
        try expect(try Data(contentsOf: store.file) == invalid, "遇到损坏配置时覆盖了原文件")
    }

    private static func subscriptionRules() throws {
        let origin = try Subscription.address(subscription)
        try expect(origin.query == "token=fixture", "订阅参数丢失")
        for address in ["", "relative", "http://example.invalid/raw", "file:///tmp/demo", "https://",
                        "https://user@example.invalid/", "https://user:key@example.invalid/"] {
            try expect((try? Subscription.address(address)) == nil, "接受了不安全的订阅地址")
        }
        let base = "https://profiles.example.invalid"
        for (text, allow) in [
            (base + "/next", true), ("HTTPS://PROFILES.EXAMPLE.INVALID:443/file", true),
            ("http://profiles.example.invalid/file", false), (base + ":8443/file", false),
            ("https://profiles.example.invalid.attacker.invalid/", false),
            ("https://other.example.invalid/", false), ("https://user:key@profiles.example.invalid/", false)
        ] {
            guard let target = URL(string: text) else { throw Failure(description: "测试 URL 无效") }
            try expect(Subscription.allowsRedirect(from: origin, to: target) == allow, "订阅重定向的同源判断错误")
            try expect(Subscription.allowsRedirect(from: target, to: origin) == allow, "初始地址未做同等校验")
        }
        let customPort = try Subscription.address(base + ":8443/v1")
        let updated = try Subscription.address(base + ":8443/v2")
        try expect(Subscription.allowsRedirect(from: customPort, to: updated), "同一非默认端口更新失败")
        let oversized = profile + String(repeating: " ", count: 2_097_152)
        try expect((try? ProxyProfile(oversized)) == nil, "接受了超过上限的配置")
    }

    private static func devicesAndMenu() throws {
        let h = Household(configured())
        let model = h.model
        var warnings: [String] = []
        model.notify = { warnings.append($0) }
        try expect(model.dhcpName == "状态未知" && model.reconnectNotice.contains("等 DHCP"), "未连接时不应提示重连")
        try expect(model.menu.icon == "network.slash" && !model.menu.dhcpAllowed, "未连接时允许开启 DHCP")
        try expect(model.tags == ["direct", "studio", "family"], "出口顺序变更")
        var state = HP_Status.with { $0.revision = 3 }
        model.receive(state)
        try expect(model.connected && model.serviceName == "已停止" && !model.menu.dhcpAllowed, "未运行状态错误")
        state.running = true
        model.receive(state)
        try expect(model.menu.icon == "clock" && !model.menu.dhcpAllowed, "网关尚未就绪时应等待")
        state.dhcpEnabled = true
        model.receive(state)
        try expect(model.dhcpName == "等待就绪" && model.menu.dhcpAllowed && model.menu.dhcpTitle == "暂停 DHCP", "尚未就绪也要能暂停 DHCP")
        state.ready = true
        state.dhcpReady = true
        state.devices = [
            HP_Device.with { $0.mac = laptop; $0.lastSeen = 200; $0.hostname = "Notebook" },
            HP_Device.with {
                $0.mac = television; $0.lastSeen = 200; $0.hostname = "TV"
                $0.ipv4 = "192.168.60.88"; $0.ipv6 = ["2001:db8::88"]
                $0.expires = 900; $0.granted = true; $0.seen4 = true; $0.advertised = true
            }
        ]
        model.receive(state)
        try expect(!model.reconnectNotice.contains("等 DHCP"), "地址分配已就绪")
        try expect(model.running && model.serviceName == "运行中" && model.dhcpName == "分配中", "同版本实时更新未显示")
        try expect(model.menu.gatewayTitle == "停止家庭服务" && model.menu.summary == "网关运行中", "窗口与菜单状态不一致")
        let devices = model.devices
        try expect(devices.map(\.mac) == [television, laptop, saved], "设备记录重复、缺少离线设备或排序错误")
        let tv = devices[0]
        let policy = model.settings.devices[television] ?? Policy()
        try expect(tv.title(policy) == "客厅电视" && tv.routeSummary(policy) == "family", "已应用的设备策略未显示")
        try expect(tv.ipv6 == ["2001:db8::88"] && tv.expires == 900 && tv.advertised && !tv.seen6, "IPv6 通告被误判为已有流量")
        try expect(devices[1].title(Policy()) == "Notebook" && devices[2].lastSeen == 0, "设备名称或离线状态错误")
        state.revision = 4
        state.fault = "测试故障"
        model.receive(state)
        model.receive(state)
        try expect(warnings == ["测试故障"] && model.menu.icon == "exclamationmark.triangle", "相同故障重复弹出")
        model.receive(HP_Status.with { $0.revision = 2; $0.fault = "过期故障" })
        try expect(model.running && model.status.revision == 4 && warnings.count == 1, "过期快照倒退")
        state.fault = ""
        model.receive(state)
        state.fault = "测试故障"
        model.receive(state)
        try expect(warnings.count == 2, "恢复后再次故障未通知")
        h.proxy.connected = true
        try expect(model.menu.tunnelTitle == "停止本机代理", "本机代理开关与家庭服务耦合")
    }

    private static func offlineEdits() async throws {
        let h = Household(Workspace())
        var refreshed = 0
        h.model.forceRefresh = { refreshed += 1 }
        try await h.model.updateProfile(profile, subscription: subscription, automatic: true)
        let savedProfile = h.model.workspace
        try expect(savedProfile.previousProfile == ProxyProfile.direct && savedProfile.updated != nil, "没有保留前一版配置")
        try expect(savedProfile.autoUpdate && savedProfile.subscription == subscription && h.model.needsApply, "离线设置应待应用")
        try expect(h.store.value == savedProfile && refreshed == 1, "离线保存或界面刷新失败")
        try await h.model.updateProfile(profile, subscription: "", automatic: true)
        try expect(!h.model.workspace.autoUpdate && h.model.workspace.previousProfile == ProxyProfile.direct, "清空订阅未关闭更新或覆盖历史")
        let before = h.model.workspace
        try await rejects("不安全的订阅被保存") {
            try await h.model.updateProfile(profile, subscription: "http://example.invalid/", automatic: true)
        }
        try await rejects("无效配置被保存") {
            try await h.model.updateProfile("{", subscription: "", automatic: false)
        }
        try expect(h.model.workspace == before && h.store.attempts == 2 && refreshed == 2, "校验失败改变了已保存配置")
        try expect(await h.gateway.calls.isEmpty, "离线编辑访问了家庭网关")
    }

    private static func commands() async throws {
        let empty = Household(Workspace())
        try await rejects("缺少网口仍可启动后台旧配置") { try await empty.model.command(.start) }
        try await empty.model.startLocal()
        try expect(await empty.gateway.actions.isEmpty, "单独启动本机代理触发了网关开关")
        try expect(await empty.gateway.changes.first?.localOnly == true, "未使用本机网络自动模式")
        try expect(empty.proxy.starts.count == 1 && !empty.model.running && !empty.model.needsApply,
                   "未配置家庭网关时无法独立启动本机代理")
        try expect(empty.model.usingService && empty.model.menu.summary == "本机代理已连接",
                   "只开本机时服务状态不正确")

        let h = Household(configured())
        try await h.model.command(.start)
        try expect(await h.gateway.calls == ["status", "apply", "action"], "启动未先同步配置")
        try expect(h.model.running && h.model.dhcpName == "已暂停" && h.model.menu.dhcpAllowed, "启动不应自动开启 DHCP")
        try await rejects("未确认原 DHCP 已关闭") { try await h.model.command(.enableDhcp) }
        try expect(!h.model.status.dhcpEnabled && h.model.status.revision == 12, "失败操作错误地提前改变状态")
        try await h.model.command(.enableDhcp, confirmed: true)
        try await h.model.command(.pauseDhcp)
        try await h.model.command(.stop)
        let actions = await h.gateway.actions
        try expect(actions.map(\.operation) == [.start, .enableDhcp, .enableDhcp, .pauseDhcp, .stop], "家庭服务操作顺序错误")
        try expect(actions.map(\.confirmed) == [false, false, true, false, false], "DHCP 确认被忽略或串用")
        try expect(actions.map(\.revision) == [11, 12, 12, 13, 14], "操作未使用最近一次成功的版本")
        try expect(!h.model.running && h.model.status.revision == 15, "停止状态未同步")

        let local = Household(configured())
        try await local.model.startLocal()
        try expect(await local.gateway.calls == ["status", "apply", "local"], "启动本机代理不应启动家庭服务")
        try expect(local.proxy.starts.first?.config == "local-11" && local.proxy.starts.first?.lan == "192.168.60.2/23", "本机使用的配置错误")
        try await local.model.command(.stop)
        try expect(local.proxy.connected && local.proxy.stops == 0, "停止家庭服务时误停本机代理")
    }

    private static func routingApproval() async throws {
        let h = Household(configured())
        try await h.model.connect()
        let source = """
        {
          // 由用户保留的入口
          "inbounds":[{"type":"tun","tag":"old"}],
          "endpoints":[{"type":"tailscale","tag":"mesh","advertise_exit_node":true}],
          "outbounds":[{"type":"direct","tag":"direct"},{"type":"socks","tag":"studio","server":"192.0.2.99","server_port":1080},
            {"type":"selector","tag":"family","outbounds":["direct","studio","mesh"]}],
          "route":{"auto_detect_interface":true,"final":"family"}
        }
        """
        try await rejects("文件路由开关同时批准了出口发布") {
            try await h.model.updateProfile(source, subscription:"", automatic:false, fileRouting:true)
        }
        try expect(await h.gateway.changes.isEmpty, "未确认的发布权限已交给后台")
        try await h.model.updateProfile(source, subscription:"", automatic:false, allowEndpointAccess:true, fileRouting:true)
        let change = await h.gateway.changes.last
        try expect(h.model.workspace.profile == source && h.model.fileRouting && !h.model.needsApply,
                   "丢失原文或配置状态未同步")
        try expect(change?.allowEndpointAccess == true && change?.fileRouting == true &&
                   change?.singBox.contains("mesh") == true && change?.singBox.contains("auto_detect_interface") == false &&
                   change?.singBox.contains("inbounds") == false, "原生配置和受管字段混淆")
        try expect(h.model.settings.rules.count == 2 && h.model.settings.devices[television]?.outbound == "family" &&
                   h.model.tags.contains("mesh"), "文件路由丢失原有策略或未刷新端点")
        try await h.model.updateProfile(profile, subscription:"", automatic:false)
        let restored = await h.gateway.changes.last
        try expect(restored?.allowEndpointAccess == false && restored?.fileRouting == false &&
                   !h.model.tags.contains("mesh") && h.model.settings == configured().settings,
                   "恢复普通配置继承了旧权限或丢失设备策略")
    }

    private static func synchronizedSave() async throws {
        let old = configured()
        var next = old
        next.settings.leaseHours = 6
        let h = Household(old)
        h.proxy.connected = true
        try await h.model.connect()
        var faults: [String] = []
        h.model.notify = { faults.append($0) }
        await h.gateway.duringApply { [model = h.model] in
            let transient = HP_Status.with { $0.revision = 10; $0.fault = "更新中的旧状态" }
            await model.receive(transient)
        }
        try expect(try await h.model.save(next), "已连接但未应用设置")
        let changes = await h.gateway.changes
        try expect(changes.count == 1 && changes.first?.revision == 10 && changes.first?.config == next.settings.wire, "后台未收到正确版本或设置")
        try expect(changes.first?.singBox == profile && h.proxy.reloads.map(\.revision) == [11], "本机代理未跟随最新配置")
        try expect(h.model.workspace == next && h.store.value == next && !h.model.needsApply, "保存后窗口与文件不一致")
        try expect(faults.isEmpty, "更新过程中的旧状态触发了故障警告")
        try await rejects("仍有设备引用的节点被移除") {
            try await h.model.updateProfile(ProxyProfile.direct, subscription: "", automatic: false)
        }
        try expect(await h.gateway.changes.count == 1, "错误配置已发往后台")
        try expect(h.store.attempts == 1 && h.model.workspace == next, "引用校验失败后丢失已保存设置")
    }

    private static func failedSaves() async throws {
        let old = configured()
        var next = old
        next.settings.leaseHours = 8
        let rejected = Household(old, failedChanges: [1])
        rejected.proxy.connected = true
        try await rejected.model.connect()
        try await rejects("后台拒绝配置却保存成功") { _ = try await rejected.model.save(next) }
        try expect(rejected.store.attempts == 0 && rejected.proxy.reloads.isEmpty && rejected.model.workspace == old, "后台拒绝后仍更新本机")

        for diskFailure in [false, true] {
            let h = Household(old)
            h.proxy.connected = true
            h.proxy.failedReloads = diskFailure ? [] : [1]
            h.store.failSave = diskFailure
            try await h.model.connect()
            try await rejects("本机或磁盘失败未传回界面") { _ = try await h.model.save(next) }
            let changes = await h.gateway.changes
            try expect(changes.map(\.config) == [next.settings.wire, old.settings.wire], "未恢复后台配置")
            try expect(changes.map(\.revision) == [10, 11] && h.proxy.reloads.map(\.revision) == [11, 12], "回退使用过期版本")
            try expect(h.model.workspace == old && h.store.value == old && !h.model.needsApply, "回退后仍显示新配置")
            try expect(h.store.attempts == (diskFailure ? 1 : 0), "本机未接受配置前写入了文件")
        }

        let rollback = Household(old, failedChanges: [2])
        rollback.store.failSave = true
        try await rollback.model.connect()
        try await rejects("回退失败未提示") { _ = try await rollback.model.save(next) }
        try expect(rollback.model.needsApply && rollback.model.workspace == old, "回退失败未标记不同步")
        let first = Household(Workspace())
        first.store.failSave = true
        try await first.model.connect()
        try await rejects("首次保存失败未提示") { _ = try await first.model.save(next) }
        try expect(first.model.needsApply && first.model.workspace == Workspace(), "首次保存失败后后台和本机状态不同步")
    }

    private static func singleAction() async throws {
        let h = Household(Workspace())
        let model = h.model
        var problems: [String] = []
        var executed = 0
        model.problem = { problems.append($0) }
        func waitForIdle() async throws {
            let end = ContinuousClock.now + .seconds(3)
            while model.busy {
                guard ContinuousClock.now < end else { throw Failure(description: "操作没有结束") }
                await Task.yield()
            }
        }
        model.run { executed += 1; throw Validation.message("模拟操作失败") }
        model.run { executed += 1 }
        try expect(model.busy, "操作开始时未设置忙碌状态")
        try await waitForIdle()
        try expect(executed == 1 && problems == ["模拟操作失败"], "操作并发重复执行或错误提示不正确")
        model.run { throw CancellationError() }
        try await waitForIdle()
        try expect(!model.busy && problems.count == 1, "取消被当作故障或界面一直忙碌")
    }

    private static func shortcuts() async throws {
        let h = Household(configured())
        try await h.model.connect()
        var snapshot = h.model.status
        snapshot.running = true
        snapshot.traffic.running = true
        snapshot.traffic.groups = [
            HP_Group.with { $0.tag = "family"; $0.type = "selector"; $0.candidates = ["studio","direct"]; $0.selected = "studio" },
            HP_Group.with { $0.tag = "auto"; $0.type = "urltest"; $0.candidates = ["studio","direct"] }
        ]
        snapshot.devices = [HP_Device.with { $0.mac = laptop; $0.hostname = "客厅电视"; $0.ipv4 = "192.168.60.91" }]
        h.model.receive(snapshot)
        try expect(h.model.manualGroups.map(\.tag) == ["family"],"自动选择组不应提供手动切换")
        try expect(Set(h.model.deviceShortcuts.map(\.title)).count == 3,"同名设备未区分")
        try await rejects("菜单允许不存在的节点") { try await h.model.selectNode(group:"family",node:"absent") }
        try await h.model.selectNode(group:"family",node:"direct")
        try expect(h.model.settings.selections["family"] == "direct","菜单切换未保存")
        let notice = try await h.model.toggleDevice(television)
        try expect(notice.contains("等 DHCP"),"暂停期间不应立即重连")
        try expect(h.model.settings.devices[television]?.managed == false,"菜单接管未同步")
        try expect(h.model.settings.devices[television]?.alias == "客厅电视","菜单切换覆盖了设备别名")
    }

    private static func selectorsWhileStopped() async throws {
        for online in [true,false] {
            let h = Household(configured())
            if online { try await h.model.connect() }
            try await h.model.selectNode(group:"family",node:"direct")
            try expect(h.store.value.settings.selections["family"] == "direct", "关闭服务时无法预选")
            try expect(h.model.manualGroups.first?.selected == "direct", "菜单未显示当前预选")
            try expect(h.model.needsApply == !online, "预选同步状态不正确")
            try await h.model.resetSelection(group:"family")
            try expect(h.store.value.settings.selections["family"] == nil &&
                       h.model.manualGroups.first?.selected == "direct", "未恢复配置中的默认值")
            try await rejects("没有覆盖项时仍可恢复") { try await h.model.resetSelection(group:"family") }
            try expect(await h.gateway.actions.isEmpty, "预选节点触发了服务开关")
            if !online { try expect(await h.gateway.calls.isEmpty, "离线预选请求了服务") }
        }
        let h = Household(configured())
        var live = HP_Status.with { $0.revision = 10; $0.running = true; $0.traffic.running = true }
        var group = HP_Group.with {
            $0.tag = "family"; $0.type = "selector"; $0.candidates = ["direct","studio"]; $0.selected = "studio"
        }
        for kind in ["missing","urltest","stale","duplicate"] {
            group.type = kind == "urltest" ? kind : "selector"
            group.candidates = kind == "stale" ? ["studio","unknown"] : ["direct","studio"]
            live.traffic.groups = kind == "missing" ? [] : kind == "duplicate" ? [group,group] : [group]
            h.model.receive(live)
            try await rejects("运行状态不符时开放了节点切换") {
                try await h.model.selectNode(group:"family",node:"direct")
            }
        }
        try expect(h.store.attempts == 0, "过期节点改变了设置")
    }

    private static func offlineDraftRecovery() async throws {
        let original = configured()
        let h = Household(original)
        try await h.model.command(.start)
        let offline = HomeViewModel(gateway:h.gateway,store:h.store,tunnel:h.proxy)
        var draft = original
        draft.settings.first = "192.168.60.40"
        _ = try await offline.save(draft)
        draft.settings.leaseHours = 6
        _ = try await offline.save(draft)
        let persisted = try JSONDecoder().decode(Workspace.self,from:JSONEncoder().encode(h.store.value))
        let reopened = HomeViewModel(gateway:h.gateway,store:MemoryWorkspace(persisted),tunnel:h.proxy)
        try expect(reopened.needsApply, "重启后忘记离线修改")
        try await reopened.connect()
        try expect(reopened.settings.first == draft.settings.first && reopened.displayedSettings == original.settings.wire,
                   "把尚未生效的地址池显示为实际配置")
        try expect(!reopened.menu.dhcpAllowed, "配置未同步时可启用 DHCP")
        try await rejects("离线草稿可直接开启后台旧地址池") { try await reopened.command(.enableDhcp,confirmed:true) }
        h.proxy.connected = true
        h.proxy.failedReloads = [1]
        try await rejects("应用失败没有保留草稿") { _ = try await reopened.save(reopened.workspace) }
        let changes = await h.gateway.changes
        try expect(changes.last?.config == original.settings.wire && reopened.needsApply,
                   "回退时错误地应用了离线草稿")
        _ = try await reopened.save(reopened.workspace)
        try expect(!reopened.needsApply && reopened.menu.dhcpAllowed && reopened.displayedSettings == draft.settings.wire,
                   "重新应用后仍被标记为草稿")
        var alone = reopened.status
        alone.config = original.settings.wire
        alone.dhcpEnabled = true
        alone.desiredRunning = true
        alone.running = false
        reopened.receive(alone)
        try expect(reopened.needsApply && reopened.homeRequested && reopened.menu.dhcpAllowed &&
                   reopened.menu.gatewayTitle == "停止并取消恢复", "掉线期间不能撤销 DHCP 或取消恢复")
        try await reopened.command(.pauseDhcp)
        try await reopened.command(.stop)
        try expect(!reopened.homeRequested, "用户停止后仍等待恢复")
    }

    private static func refreshDuringOperation() async throws {
        var w = configured()
        w.autoUpdate = true
        w.subscription = subscription
        let changed = profile.replacingOccurrences(of:"192.0.2.100",with:"192.0.2.101")
        func waitForIdle(_ model: HomeViewModel) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while model.busy || model.fetchingSubscription {
                guard ContinuousClock.now < deadline else { throw Failure(description:"订阅未完成") }
                await Task.yield()
            }
        }
        for action in ["pause","stop","edit","same","invalid","publish"] {
            let h = Household(w)
            try await h.model.command(.start)
            try await h.model.command(.enableDhcp,confirmed:true)
            let (stream, continuation) = AsyncStream<String>.makeStream()
            defer { continuation.finish() }
            var notes: [String] = []
            h.model.notify = { notes.append($0) }
            h.model.refreshSubscriptionIfDue { _ in
                for await value in stream { return value }
                throw CancellationError()
            }
            try expect(h.model.fetchingSubscription && !h.model.busy, "下载占用了服务操作")
            switch action {
            case "pause": try await h.model.command(.pauseDhcp)
            case "stop": try await h.model.command(.stop)
            case "edit":
                var newer = h.model.workspace
                newer.subscription = "https://profiles.example.invalid/new"
                _ = try await h.model.save(newer)
            default: break
            }
            let publish = #"{"endpoints":[{"type":"tailscale","tag":"mesh","advertise_routes":["192.168.60.0/23"]}]}"#
            continuation.yield(action == "invalid" ? "{}" : action == "publish" ? publish : changed)
            try await waitForIdle(h.model)
            try expect(h.model.workspace.profile == (action == "same" ? changed : profile),
                       "下载结果覆盖了新状态或没有正确应用")
            try expect(notes.isEmpty == (action != "invalid" && action != "publish"), "订阅失败没有给出准确提示")
            if action == "publish" {
                try expect(notes.first?.contains("权限") == true && h.model.workspace.allowEndpointAccess != true,
                           "订阅自动开启了家庭网段发布")
            }
            if action == "pause" { try expect(!h.model.status.dhcpEnabled, "下载时无法暂停 DHCP") }
            if action == "stop" { try expect(!h.model.running, "下载后错误地重启了网关") }
        }
        let local = Household(configured())
        local.proxy.connected = true
        var snapshot = HP_Status()
        snapshot.localAttached = true
        snapshot.localTraffic.connections = [HP_Flow.with { $0.id = 1; $0.active = true }]
        local.model.receive(snapshot)
        try expect(local.model.localTraffic.connections.count == 1, "本机连接未显示")
        snapshot.localAttached = false
        local.model.receive(snapshot)
        try expect(local.model.localTraffic.connections.isEmpty, "断开后仍显示旧连接")

    }

    #if DEBUG
    private static func previewFixtures() async throws {
        let ready = HomeViewModel.preview()
        let second = HomeViewModel.preview()
        let conflict = HomeViewModel.preview(.conflict)
        let stopped = HomeViewModel.preview(.inactive)
        try expect(ready.isPreview && conflict.isPreview && stopped.isPreview,"预览不能使用生产环境")
        try expect(ready.devices.count == 8 && ready.running && ready.status.dhcpReady,"预览设备状态有误")
        try expect(conflict.status.ready && !conflict.status.dhcpReady && !conflict.status.fault.isEmpty,"预览未显示 DHCP 冲突")
        try expect(!stopped.running && !stopped.menu.dhcpAllowed, "停机预览不可分配地址")
        try expect(!ready.status.traffic.connections.isEmpty && !ready.status.events.isEmpty, "预览缺少数据")
        let insights = ready.insights
        try expect(insights.outbounds.count >= 4 && insights.hosts.count >= 5 && insights == second.insights,
                   "预览流量分布不完整或不稳定")
        try expect(Set(insights.ruleHits.keys) == Set(1...ready.settings.rules.count) &&
                   ready.tailscaleNetworks.first.map({ TailnetViewModel($0).onlinePeers >= 2 }) == true,
                   "预览缺少例外规则命中或在线对端")
        let id = "02:34:56:78:01:23"
        _ = try await ready.toggleDevice(id)
        try expect(ready.settings.devices[id]?.managed == false && second.settings.devices[id]?.managed == true, "预览之间存在共享状态")
    }
    #endif

    private static func localPathTransitions() async throws {
        func waitFor(_ reason: String, _ ready: @MainActor () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(3)
            while !ready() {
                guard ContinuousClock.now < end else { throw Failure(description: reason) }
                await Task.yield()
            }
        }

        // Start on link A. Before the local extension reports success, a
        // real status update supplies link B and its new VM DNS address.
        let h = Household(configured())
        _ = await h.gateway.changeLink("before")
        let dns = "fd12:3456:789a::53"
        h.proxy.duringStart = {
            let newer = await h.gateway.changeLink("after", dns6: dns)
            h.model.receive(newer)
        }
        h.model.run { try await h.model.startLocal() }
        try await waitFor("启动期间换网后未自动更新本机排除地址") {
            !h.model.busy && !h.proxy.reloads.isEmpty
        }
        try expect(h.proxy.starts.first?.lanIpv6 == [] && h.proxy.reloads.first?.lanIpv6 == [dns + "/128"],
                   "启动时把旧网口配置误标为已更新")
        await h.model.reconcileLocalPath()
        try expect(h.proxy.reloads.count == 1 && h.proxy.stops == 0, "一次网口变化触发多次重载")

        // Losing the entire inventory produces two empty fields. Do not
        // confuse that transition with the first uninitialized snapshot.
        let missing = await h.gateway.changeLink("", available: false)
        h.model.receive(missing)
        try await waitFor("全部网口消失时本机仍运行旧配置") { !h.model.busy && h.proxy.stops == 1 }
        let calls = await h.gateway.calls
        try expect(calls.filter { $0 == "local" }.count == 3 && !h.proxy.connected,
                   "网口消失后没有重新核对本机配置")
        try expect(await h.gateway.actions.isEmpty, "本机路径丢失不应替用户停止家庭服务")

        // If the daemon already has exactly this configuration, a failed
        // local reload must not stand between the user and gateway startup.
        let same = Household(configured())
        try await same.model.startLocal()
        same.proxy.failedReloads = [1]
        try await same.model.command(.start)
        try expect(same.model.running && same.proxy.connected && same.proxy.reloads.isEmpty,
                   "未改配置时家庭服务被不必要的本机重载阻塞")
        try expect(await same.gateway.actions.map(\.revision) == [11], "相同配置未复用已同步的版本")

        // A genuine change still has to synchronize both sides and must
        // not send a start command after a failed local update.
        let changed = Household(configured())
        changed.proxy.connected = true
        changed.proxy.failedReloads = [1]
        try await rejects("配置尚未同步却启动了家庭服务") { try await changed.model.command(.start) }
        try expect(await changed.gateway.actions.isEmpty, "同步失败仍向家庭网关发出启动")
        try expect(changed.proxy.reloads.count == 2 && changed.store.attempts == 0 && !changed.model.needsApply,
                   "启动时的配置变更未按原有方式回退")
    }

    private static func historicalDecisions() throws {
        var flow = HP_Flow()
        flow.outbound = "节点 B"
        flow.domain = "media.invalid"
        try expect(TraceViewModel(flow).rule == "未记录", "旧快照缺少来源时不应猜测")
        flow.trace.rule.kind = "default"
        try expect(TraceViewModel(flow).rule == "默认出口", "默认出口分类")
        flow.trace.rule.kind = "profile"
        flow.trace.rule.number = 23
        flow.trace.index = 40
        flow.trace.rule.match = "domain_suffix"
        flow.trace.rule.value = "media.invalid"
        flow.trace.hops = [
            HP_RouteHop.with { $0.tag = "家庭"; $0.selected = "影音"; $0.reason = "default" },
            HP_RouteHop.with { $0.tag = "影音"; $0.selected = "节点 B"; $0.reason = "manual" }
        ]
        let decision = TraceViewModel(flow)
        try expect(decision.location == "route.rules[22]" && decision.rule == "配置规则 #23", "未显示原生规则序号")
        try expect(decision.steps.map(\.reason) == ["默认选择","手动选择"],"嵌套策略组顺序错误")
        flow.trace.hops[1].selected = "节点 A"
        flow.trace.hops[1].reason = "urltest"
        flow.outbound = "节点 A"
        try expect(decision.summary.contains("节点 B") && !decision.summary.contains("节点 A"), "历史选择随策略更新而变化")
        try expect(TraceViewModel(flow).steps[1].reason == "自动选择", "自动策略组显示错误")
        flow.trace.rule.kind = "device"; flow.trace.rule.mac = television
        try expect(TraceViewModel(flow).scope == television.uppercased(), "缺少来源设备")
        flow.trace.rule.kind = "exception"; flow.trace.rule.mac = ""; flow.trace.rule.number = 1
        try expect(TraceViewModel(flow).scope == "全局" && TraceViewModel(flow).rule == "例外规则 #1", "全局例外规则显示错误")
        flow.trace.rule.match = "logical"; flow.trace.rule.value = ""
        try expect(TraceViewModel(flow).condition == "逻辑规则", "逻辑条件应明确标记")
    }

    private static func trafficInsights() throws {
        func flow(_ tag: String, _ source: String, _ target: String, _ down: Int64, _ up: Int64) -> HP_Flow {
            HP_Flow.with {
                $0.outbound = tag; $0.source = source; $0.destination = target
                $0.downloadBytes = down; $0.uploadBytes = up; $0.active = true
                $0.trace.rule.kind = "exception"; $0.trace.rule.number = 2
            }
        }
        var flows = [
            flow("node4", "[2001:db8::5]:80", "[2001:db8::1]:443", 90, 10),
            flow("node10", "192.168.60.88:55", "192.0.2.3:80", 30, 10),
            flow("node2", "10.0.0.2", "192.0.2.4:443", 20, 20),
            flow("node1", "10.0.0.1", "host.example:123", 10, 30),
            flow("node4", "2001:db8::5", "2001:db8::1", 10, 0)
        ]
        flows[0].trace.hops = [
            HP_RouteHop.with { $0.tag = "family"; $0.selected = "auto" },
            HP_RouteHop.with { $0.tag = "auto"; $0.selected = "node4" },
            HP_RouteHop.with { $0.tag = "family" }
        ]
        flows[2].domain = "site.example"; flows[2].trace.rule.kind = "profile"
        flows[3].active = false
        flows[4].trace.rule.number = 0
        let all = InsightsViewModel(flows: flows)
        try expect(all.totalConnections == 4 && all.totalDownload == 160 && all.totalUpload == 70,
                   "已结束的连接应保留流量并排除在活动计数之外")
        try expect(all.outbounds.map(\.name) == ["node4", "node2", "node10", "node1"], "同流量出口未按活动数和名称排序")
        try expect(all.hosts.first?.name == "2001:db8::1" && all.hosts.first?.bytes == 110 &&
                   Set(all.hosts.map(\.name)) == ["2001:db8::1", "192.0.2.3", "site.example", "host.example"],
                   "域名优先级或目标端口处理错误")
        try expect(all.ruleHits == [2: 2], "例外命中混入配置规则、无编号规则或历史连接")
        try expect(all.nodeLoad == ["family": 1, "auto": 1, "node4": 2, "node10": 1, "node2": 1],
                   "嵌套策略组和最终节点未按活动连接去重")
        let top = InsightsViewModel(flows: flows, deviceName: { $0 == "2001:db8::5" ? "电视" : nil }, limit: 2)
        try expect(top.outbounds.map(\.name) == ["node4", "node2", "其他"] &&
                   top.outbounds.last == .init(name: "其他", connections: 1, download: 40, upload: 40, fraction: 80.0 / 230),
                   "其余出口的流量或比例错误")
        try expect(top.devices.map(\.name) == ["电视", "10.0.0.2", "其他"] && top.devices.first?.connections == 2 &&
                   top.devices.last?.bytes == 80 && top.hosts.count == 2 && top.hosts.first?.fraction == 110.0 / 230,
                   "设备归并或热门主机截取错误")
        for shares in [all.outbounds, top.hosts, top.devices] {
            try expect(shares.allSatisfy { $0.fraction.isFinite && $0.fraction >= 0 } &&
                       shares.reduce(0.0) { $0 + $1.fraction } <= 1, "占比超出范围")
        }
        let home = Household(configured()).model
        var snapshot = HP_Status.with {
            $0.running = true; $0.localAttached = true; $0.localTraffic.connections = flows
            $0.traffic.connections = flows
            $0.devices = [HP_Device.with {
                $0.mac = television; $0.ipv4 = "192.168.60.88"; $0.ipv6 = ["2001:db8:0:0::5"]
            }]
        }
        home.receive(snapshot)
        try expect(home.insights.totalConnections == 4 && home.insights.devices.first?.name == "客厅电视" &&
                   home.insights.devices.first?.bytes == 150, "网关统计混入本机流量或未合并设备的双栈地址")
        for i in flows.indices { flows[i].downloadBytes = 0; flows[i].uploadBytes = 0 }
        snapshot.traffic.connections = flows
        home.receive(snapshot)
        try expect(home.insights.outbounds.map(\.fraction) == [0.5, 0.25, 0.25, 0], "同版本更新未刷新，或零流量未按活动连接分配")
        let idle = InsightsViewModel(flows: [flows[3]])
        try expect(idle.isEmpty && idle.outbounds.first?.fraction == 0, "无活动连接时占比应为零")
        snapshot.running = false
        home.receive(snapshot)
        try expect(home.insights == .empty, "网关停止后仍有流量统计")
    }

    private static func connectionFilters() throws {
        typealias Chip = ConnectionsViewModel.Chip
        let direct = HP_Flow.with { $0.trace.finalType = "direct"; $0.outbound = "direct"; $0.domain = "one.example" }
        let other = HP_Flow.with { $0.outbound = "node2"; $0.active = true; $0.domain = "two.example" }
        let third = HP_Flow.with { $0.outbound = "node10" }
        let first = HP_Traffic.with { $0.connections = [third, direct, other, direct] }
        let latest = HP_Traffic.with { $0.connections = [other] }
        var list = ConnectionsViewModel()
        list.update(gateway: first, local: latest, running: true)
        let chips = [Chip(name: "直连", count: 2), Chip(name: "node2", count: 1), Chip(name: "node10", count: 1)]
        list.outboundFilter = "直连"
        try expect(list.rows.map(\.flow) == [direct, direct] && list.outboundChips == chips, "未按最终出口筛选或统计全部连接")
        list.query = "two.example"
        try expect(list.countText == "0 条" && list.outboundChips == chips, "搜索与出口筛选未取交集或改变了统计")
        list.query = ""
        list.paused = true
        list.update(gateway: first, local: latest, running: false)
        list.update(gateway: latest, local: first, running: true)
        try expect(list.countText == "2 条" && list.outboundChips == chips, "暂停时快照被替换")
        list.paused = false
        try expect(list.rows.isEmpty && list.outboundFilter == "直连" &&
                   list.outboundChips == [Chip(name: "node2", count: 1), Chip(name: "直连", count: 0)],
                   "恢复时未使用最新快照或丢失了已选出口")
        list.outboundFilter = nil
        try expect(list.rows.map(\.flow) == [other] && list.outboundChips == [Chip(name: "node2", count: 1)], "取消筛选后仍有空出口")
        list.scope = .local
        try expect(list.outboundChips == chips && list.rows.map(\.flow) == first.connections, "本机范围未应用最新快照")
    }

    private static func tailnetProjection() throws {
        func region(_ code: String, _ us: Int64) -> HP_DerpRegion {
            HP_DerpRegion.with { $0.code = code; $0.latencyUs = us; $0.v4Us = us }
        }
        func peer(_ name: String, _ path: String, online: Bool = true) -> HP_TailscalePeer {
            HP_TailscalePeer.with {
                $0.name = name; $0.online = online; $0.active = !path.isEmpty; $0.path = path; $0.lastSeen = 1_800_000_000
            }
        }
        var network = HP_TailscaleNetwork.with {
            $0.hostname = "Mac"; $0.addresses = ["100.64.0.1", "fd00::1"]; $0.state = "Running"; $0.homeDerp = "hkg"
            $0.report.checkedAt = 1_800_000_000; $0.report.udp = true; $0.report.mappingVaries = false
            $0.report.regions = [region("sin", 0), region("lax", 40_000), region("nrt", 10_000), region("HKG", 20_000)]
            $0.totalPeers = 8
            $0.peers = [peer("B", "", online: false), peer("A", ""), peer("E", "peer-relay"), peer("D", "derp"), peer("C", "direct")]
        }
        let view = TailnetViewModel(network)
        try expect(view.title == "Tailscale" && view.subtitle == "Mac  100.64.0.1" && view.stateTone == .good &&
                   view.facts == [.init(label: "本机地址", value: "100.64.0.1\nfd00::1")], "网络标题、地址或状态错误")
        try expect(view.metrics.map(\.value) == ["100.64.0.1", "HKG", "在线 4 / 8"] &&
                   view.metrics.compactMap(\.detail) == ["fd00::1", "20 ms"], "首选 DERP 或可见对端统计错误")
        try expect(view.checks.map(\.ok) == [true, false, false] && view.nat == "NAT 映射一致" && view.checkedAt != nil,
                   "网络检查或 NAT 映射丢失")
        try expect(view.regions.map(\.code) == ["HKG", "NRT", "LAX", "SIN"] && view.regions.first?.preferred == true &&
                   view.regions.map(\.fraction) == [0.5, 0.25, 1, 0] && view.regions.last?.latency == "—", "地区顺序或延迟比例错误")
        try expect(view.peers.map(\.name) == ["C", "D", "E", "A", "B"] && view.peers.map(\.pathTone) == [.good, .accent, .accent, .muted, .muted] &&
                   view.peers.compactMap(\.lastSeen).count == 1 && view.peers.last?.lastSeen == view.checkedAt.map { "上次在线 " + $0 },
                   "对端路径顺序、颜色或上次在线时间错误")
        network.state = "NeedsLogin"
        let pending = TailnetViewModel(network)
        try expect(pending.stateTone == .warning && pending.checks.isEmpty && pending.nat == nil && pending.regions.isEmpty &&
                   pending.onlinePeers == 0 && pending.peers.allSatisfy { $0.state == "状态未知" && $0.path == nil && $0.lastSeen == nil },
                   "登录前仍展示上次连接状态")
        network.state = "Stopped"
        try expect(TailnetViewModel(network).stateTone == .muted, "停止时状态颜色错误")
        network.state = "Running"; network.clearReport()
        try expect(TailnetViewModel(network).checks.isEmpty, "缺少报告时不应显示网络检查失败")
    }

    private static func coexistence() async throws {
        let h = Household(configured())
        try await h.model.startLocal()
        var state = h.model.status
        state.linkEpoch = "one"
        state.dns6 = "fd12:3456:789a::53"
        state.running = true
        state.ready = true
        state.dhcpReady = true
        h.model.receive(state)
        await h.model.reconcileLocalPath()
        try expect(h.proxy.reloads.count == 1 && h.proxy.stops == 0,"先启本机后启网关，没有更新排除地址")
        await h.model.reconcileLocalPath()
        try expect(h.proxy.reloads.count == 1, "相同网口反复重载")
        state.linkEpoch = "two"
        h.model.receive(state)
        await h.model.reconcileLocalPath()
        try expect(h.proxy.reloads.count == 2, "前缀改变未更新")
        state.linkEpoch = "three"
        h.proxy.failedReloads = [3]
        h.model.receive(state)
        await h.model.reconcileLocalPath()
        try expect(h.proxy.stops == 1 && h.model.running && h.model.status.dhcpReady,"不安全的网口变化应仅停本机代理")
    }

    // MARK: - Insights batch 2

    private static func connectionInspector() throws {
        let device = DeviceRecord(mac: television, hostname: "TV", ipv4: "192.168.60.88",
                                  ipv6: ["2001:0DB8:0:0::5", "2001:db8::5", "fe80::1", "::1", "fd00::1%en0"])
        let policy = Policy(alias: "客厅电视", fixed: "192.168.60.99")
        let filter = ConnectionsViewModel.deviceFilter(for: device, policy: policy)
        try expect(filter.title == "客厅电视" && filter.addresses == ["192.168.60.88", "2001:db8::5"],
                   "设备筛选应归一化双栈地址，排除预留和非路由地址")
        func flow(_ id: Int64, _ source: String, _ domain: String, _ outbound: String) -> HP_Flow {
            HP_Flow.with {
                $0.id = id; $0.active = id != 5; $0.source = source; $0.domain = domain; $0.outbound = outbound
                $0.downloadBytes = 10 * id; $0.uploadBytes = id
                $0.trace.rule.kind = id == 3 ? "profile" : "exception"
                $0.trace.rule.number = id == 4 ? 2 : 1
            }
        }
        var flows = [flow(1, "192.168.60.88:443", "video.test", "东京"),
                     flow(2, "[2001:db8::5]:80", "music.test", "东京"),
                     flow(3, "2001:DB8:0:0:0:0:0:5", "video.test", "香港"),
                     flow(4, device.ipv4, "news.test", "新加坡"),
                     flow(5, "2001:db8::5", "", "direct"),
                     flow(6, policy.fixed, "video.other", "首尔")]
        flows[4].destination = "[2001:db8::8]:443"
        flows[4].trace.finalType = "direct"
        let activity = ConnectionsViewModel.activity(flows: flows, addresses: filter.addresses)
        try expect(activity.connections == 4 && activity.download == 150 && activity.upload == 15 &&
                   activity.topHosts.map(\.name) == ["2001:db8::8", "video.test", "news.test"] &&
                   activity.topHosts[1].connections == 2 && activity.topHosts[1].fraction == 44.0 / 165,
                   "设备活动未合并同一主机、区分活跃连接或限制前三项")
        try expect(ConnectionsViewModel.activity(flows: flows, addresses: []) ==
                   DeviceActivity(connections: 0, download: 0, upload: 0, topHosts: []), "无地址设备匹配到了连接")
        var list = ConnectionsViewModel()
        list.update(gateway: HP_Traffic.with { $0.connections = flows }, local: HP_Traffic(), running: true)
        let all = list.summary(selection: nil)
        try expect(all.count == 6 && all.active == 5 && all.download == 210 && all.upload == 21 &&
                   all.outbounds.map(\.name) == ["首尔", "直连", "新加坡", "东京"] &&
                   all.hosts.map(\.name) == ["video.other", "2001:db8::8", "video.test", "news.test"],
                   "检查器应只返回前四个出口和主机，并按最终出口归并")
        list.deviceFilter = filter
        list.sort = (.download, false)
        try expect(list.rows.map(\.flow.id) == [5, 4, 3, 2, 1] && list.summary().download == 150,
                   "筛选后的检查器混入了其他设备")
        let selected = list.summary(selection: IndexSet([0, 2, 99]))
        try expect(selected.count == 2 && selected.active == 1 && selected.download == 80 && selected.upload == 8 &&
                   selected.outbounds.map(\.name) == ["直连", "香港"] && selected.hosts.first?.fraction == 55.0 / 88,
                   "多选未按排序后可见行统计或未忽略失效索引")
        try expect(list.summary(selection: IndexSet()).count == 0, "空选区不应统计全部连接")
        list.ruleFilter = .init(number: 1, title: "规则 #1")
        try expect(list.rows.map(\.flow.id) == [5, 2, 1], "例外筛选混入配置规则、其他编号或遗漏历史连接")
        list.outboundFilter = "东京"
        list.query = " VIDEO "
        let filters = list.activeFilters
        try expect(list.rows.map(\.flow.id) == [1] && filters.map(\.title) == ["客厅电视", "规则 #1", "东京", "VIDEO"],
                   "组合筛选或标签错误")
        list.clear(filters[3])
        try expect(list.rows.map(\.flow.id) == [2, 1], "清除搜索时丢失其他条件")
        list.clear(filters[2])
        list.clear(filters[0])
        try expect(list.rows.map(\.flow.id) == [6, 5, 2, 1], "移除设备和出口后没有保留例外筛选")
        list.clear(filters[1])
        try expect(list.activeFilters.isEmpty && list.summary() == all, "清除筛选后统计未恢复")
    }

    private static func chartReadout() throws {
        let empty = RateHistory()
        try expect(empty.sample(atFraction: 0.5) == nil && empty.stats(in: nil) == nil, "空图表不应返回速率")
        let history = RateHistory(samples: [GatewayRate(time: 40, upload: 9, download: 3),
                                            GatewayRate(time: 70, upload: 3, download: 12),
                                            GatewayRate(time: 85, upload: 2, download: 6),
                                            GatewayRate(time: 100, upload: 6, download: 7)])
        try expect(history.sample(atFraction: 0)?.time == 40 && history.sample(atFraction: 1)?.time == 100 &&
                   history.sample(atFraction: 0.49)?.time == 70 && history.sample(nearest: 84)?.time == 85,
                   "悬停读数未按最近一分钟的实际时间定位")
        try expect(history.stats() == RateStats(peakDownload: 12, peakUpload: 9, averageDownload: 7, averageUpload: 5),
                   "全窗口的峰值或平均值错误")
        try expect(history.stats(in: 0.5...0.75) == RateStats(peakDownload: 12, peakUpload: 3, averageDownload: 9, averageUpload: 2.5)
                   && history.stats(in: 0.51...0.74) == nil, "选区边界或无样本范围错误")
        let short = RateHistory(samples: Array(history.samples.suffix(2)))
        try expect(short.stats(in: 0...0.5) == nil && short.sample(atFraction: 0.7)?.time == 85,
                   "不足一分钟的曲线被拉伸到整个窗口")
    }

    private static func foldedLogs() throws {
        func event(_ time: Int64, _ level: String, _ category: String = "DNS", _ message: String = "Timeout") -> HP_Event {
            HP_Event.with { $0.time = time; $0.level = level; $0.category = category; $0.message = message }
        }
        var log = LogViewModel()
        log.update(events: [event(7, "error"), event(6, "error"), event(5, "info"), event(4, "error"),
                            event(3, "error", "代理"), event(2, "warning"), event(1, "warn"), event(0, "warn", "DNS", "恢复")])
        try expect(log.entries.map(\.lastTime) == [7, 5, 4, 3, 2, 1, 0] && log.entries.first?.time == 6 &&
                   log.entries.map(\.repeats) == [2, 1, 1, 1, 1, 1, 1], "日志折叠条件、时间顺序或次数错误")
        try expect(log.levelCounts == [.all: 8, .warning: 7, .error: 4], "级别计数应保留重复事件并兼容两种警告级别")
        log.levelFilter = .warning
        log.query = " tImEoUt "
        try expect(log.entries.map(\.lastTime) == [7, 4, 3, 2, 1], "警告或搜索错误，或跨越隐藏的日志折叠")
        log.paused = true
        log.update(events: [])
        log.update(events: [event(10, "info")])
        log.levelFilter = .error
        log.query = "dns"
        try expect(log.entries.map(\.lastTime) == [7, 4] && log.levelCounts[.all] == 8, "暂停时应在冻结快照中筛选")
        log.paused = false
        try expect(log.entries.isEmpty && log.levelCounts == [.all: 1, .warning: 0, .error: 0], "恢复后筛选或计数错误")
        log.levelFilter = .all
        try expect(log.entries.first?.time == 10, "恢复后未应用最新日志")
    }

    static func main() async throws {
        let args = CommandLine.arguments
        if args.count == 3 && ["--encode", "--decode"].contains(args[1]) {
            try WireChecks.run(mode: args[1], directory: args[2])
            return
        }
        #if DEBUG
        try await previewFixtures()
        #endif
        count += try checkDeviceList()
        count += try checkConnectionList()
        count += try checkProfileSource()
        count += try checkProfileReview()
        count += try checkOverview()
        count += try checkRuleList()
        count += try checkPolicies()
        try historicalDecisions()
        try trafficInsights()
        try connectionFilters()
        try connectionInspector()
        try chartReadout()
        try foldedLogs()
        try tailnetProjection()
        try transportMapping()
        try profileStorage()
        try subscriptionRules()
        try devicesAndMenu()
        try await offlineEdits()
        try await routingApproval()
        try await coexistence()
        try await commands()
        try await localPathTransitions()
        try await shortcuts()
        try await selectorsWhileStopped()
        try await offlineDraftRecovery()
        try await refreshDuringOperation()
        try await synchronizedSave()
        try await failedSaves()
        try await singleAction()
        try await latencyChecks()
        try await dnsChecks()
        try managedHostsChecks()
        print("窗口、菜单、代理配置、订阅和失败恢复的 \(count) 项离线检查通过。")
    }
}

// MARK: - Latency and DNS

private extension RecordingGateway {
    func testLatency(_ request: HP_LatencyRequest) async throws -> HP_LatencyReply {
        HP_LatencyReply.with { reply in
            reply.results = request.tags.map { tag in
                HP_LatencyResult.with {
                    $0.tag = tag; $0.testedAt = 1_800_000_000
                    if tag == "studio" { $0.error = "超时" } else { $0.delayMs = 123 }
                }
            }
        }
    }
}

private extension ViewModelChecks {
    static func latencyChecks() async throws {
        typealias L = LatencyViewModel
        func result(_ delay: Int) -> LatencyResult {
            LatencyResult(delay: delay, error: nil, testedAt: .distantPast)
        }
        let failure = LatencyResult(delay: nil, error: "超时", testedAt: .distantPast)
        try expect(L.grade(result(299)) == .fast && L.grade(result(300)) == .medium &&
                   L.grade(result(799)) == .medium && L.grade(result(800)) == .slow, "延迟等级边界错误")
        try expect(L.grade(nil) == .untested && L.grade(failure) == .failed && L.grade(failure, testing: true) == .testing &&
                   L.text(nil) == "未测" && L.text(failure) == "超时" && L.text(result(123)) == "123 ms" &&
                   L.text(result(123), testing: true) == "测速中", "测速状态或单位错误")
        let nodes = ["slow", "failed", "fast", "tie", "new"].map {
            PolicyViewModel.Node(tag: $0, kind: "socks", selected: false, path: [])
        }
        let sorted = L.sorted(nodes: nodes, by: ["slow": result(900), "fast": result(15), "tie": result(15), "failed": failure])
        try expect(sorted.map(\.tag) == ["fast", "tie", "slow", "failed", "new"], "延迟排序更改了并列节点顺序")
        var w = Workspace()
        w.profile = profile
        let h = Household(w)
        try await rejects("停止时仍能测速") { try await h.model.testLatency([]) }
        var state = HP_Status.with { $0.localAttached = true; $0.revision = 10 }
        h.model.receive(state)
        var pending = Set<String>()
        h.model.render = { [weak model = h.model] in pending.formUnion(model?.testingTags ?? []) }
        try await h.model.testLatency([])
        state.revision += 1
        state.localAttached = false
        h.model.receive(state)
        try expect(pending == Set(h.model.tags) && h.model.testingTags.isEmpty && h.model.latency["studio"]?.delay == nil &&
                   h.model.latency["studio"]?.error == "超时" && h.model.latency["family"]?.delay == 123 &&
                   h.model.latency["direct"]?.testedAt.timeIntervalSince1970 == 1_800_000_000, "本机测速状态未保留")
        try await h.model.updateProfile(ProxyProfile.direct, subscription: "", automatic: false)
        try expect(Set(h.model.latency.keys) == ["direct"], "已删除节点仍有测速结果")
        #if DEBUG
        let preview = HomeViewModel.preview()
        let first = preview.latency
        try await preview.testLatency(["东京", "新加坡", "洛杉矶"])
        try expect(preview.latency == first && L.grade(first["东京"]) == .fast && L.grade(first["新加坡"]) == .slow &&
                   L.grade(first["洛杉矶"]) == .failed, "预览测速不稳定")
        #endif
    }

    static func dnsChecks() async throws {
        typealias DNS = DNSSettingsViewModel
        let prefix = "\u{feff}{\r\n  // 𠮷 dns\r\n  \"n\":1.000e-8,\r\n  \"d\\u006es\" /*配置*/: "
        let suffix = ", // 保留\r\n  \"route\": {\"final\": \"direct\"},\r\n}"
        let original = prefix + #"{"servers":[{"type":"hosts","tag":"local","predefined":{"z.test":"127.0.0.1","a.test":["::1"]}},],"final":"local"}"# + suffix
        var dns = DNS(profile: original)
        try expect(dns.editable && dns.hosts.first?.addresses == ["127.0.0.1"] && dns.final == "local", "Hosts 格式解析错误")
        dns.hosts[0].addresses = ["192.0.2.7", "2001:db8::7"]
        dns.servers.append(.init(tag: "加密\"DNS", kind: .https, address: "dns.example", detour: "direct"))
        let edited = try dns.applying(to: original)
        try expect(edited.utf8.starts(with: prefix.utf8) && edited.hasSuffix(suffix) && edited.contains("\r\n    \"servers\": [") &&
                   DNS(profile: edited) == dns, "DNS 编辑破坏了注释、缩进或 Hosts 内容")
        let absent = "/* { */{\n  // 原文\n  \"route\": {},\n}"
        var addition = DNS(profile: absent)
        try expect(addition.mode == .profile && (try addition.applying(to: absent)) == absent, "缺省模式不应改写配置")
        addition.mode = .custom
        addition.servers = [.init(tag: "dns", kind: .udp, address: "192.0.2.53")]
        let inserted = try addition.applying(to: absent)
        try expect(DNS(profile: inserted) == addition && inserted.hasSuffix("\n  // 原文\n  \"route\": {},\n}"), "插入 DNS 改写了其他字段")
        for text in [inserted, #"{"dns":{} /*keep*/,}"#, #"{"route":{} /*keep*/,"dns":{}}"#] {
            var reset = DNS(profile: text)
            reset.mode = .profile
            let restored = try reset.applying(to: text)
            try expect(DNS(profile: restored) == reset && (!text.contains("keep") || restored.contains("keep")), "删除 DNS 丢失注释或逗号错误")
        }
        for unsafe in [#"{"dns":{"rules":[]}}"#, #"{"dns":{"servers":[{"type":"https","headers":{"token":"private"}}]}}"#,
                       #"{"dns":{"servers":[{"type":"future"}]}}"#, #"{"dns":{"servers":[{"type":"hosts","predefined":{"a":false}}]}}"#] {
            let locked = DNS(profile: unsafe)
            try expect(!locked.editable && locked.reason != nil && (try? locked.applying(to: unsafe)) == nil &&
                       (try? addition.applying(to: unsafe)) == nil && !String(describing: locked).contains("private"), "未识别的 DNS 选项被覆盖或泄漏")
        }
        for invalid in ["localhost", "127.0.0.1", "::1", "https://dns.example", "foo..test", "999.1.1.1"] {
            var bad = addition
            bad.servers[0].address = invalid
            try expect(bad.validationMessage != nil, "接受了无效 DNS 地址")
        }
        dns.hosts[0].addresses = ["not-an-ip"]
        try expect(dns.validationMessage != nil, "接受了无效 Hosts 地址")
        var bad = addition
        bad.servers += addition.servers
        try expect(bad.validationMessage != nil, "接受了重名 DNS 服务器")
        bad = addition
        bad.final = "missing"
        try expect(bad.validationMessage != nil, "接受了不存在的默认服务器")
        var w = configured()
        w.fileRouting = true; w.subscription = subscription; w.autoUpdate = true
        let h = Household(w)
        try await h.model.connect()
        var change = DNS(profile: w.profile)
        change.servers[0].address = "192.0.2.9"
        try await h.model.saveDNS(change)
        let saved = h.model.workspace
        let applied = await h.gateway.changes.last
        try expect(saved.previousProfile == w.profile && saved.autoUpdate && saved.subscription == subscription &&
                   applied?.fileRouting == true && DNS(profile: applied?.singBox ?? "") == change, "DNS 保存绕过配置流程或丢失订阅")
        w.profile = #"{"endpoints":[{"type":"tailscale","tag":"mesh","advertise_exit_node":true}]}"#
        w.settings = GatewaySettings(); w.allowEndpointAccess = true
        let protected = Household(w)
        try await rejects("DNS 改动继承了旧文档的端点权限") { try await protected.model.saveDNS(addition) }
        try expect(protected.store.attempts == 0, "未经审核的端点配置被写入")
    }

    static func managedHostsChecks() throws {
        typealias DNS = DNSSettingsViewModel
        typealias Object = [String: Any]
        func block(_ source: String) throws -> Object {
            guard let root = try JSONSerialization.jsonObject(with: Data(source.utf8)) as? Object,
                  let dns = root["dns"] as? Object else { throw Failure(description: "缺少 DNS 配置") }
            return dns
        }
        try expect(DNS.newServerTag(existing: []) == "dns-1" &&
                   DNS.newServerTag(existing: ["dns-3", "dns-1"]) == "dns-2", "DNS 标签未使用首个可用编号")
        var draft = DNS(profile: "{}")
        draft.mode = .custom
        draft.servers = [.init(tag: "hosts", kind: .udp, address: "192.0.2.53"),
                         .init(tag: "hosts-1", kind: .tls, address: "192.0.2.54")]
        draft.hosts = [.init(domain: "Nas.test.", addresses: ["192.0.2.4"]), .init(domain: "tv.test", addresses: ["::1"])]
        try expect(draft.validationMessage == nil, "缺少手工 Hosts 服务器时无法保存映射")
        let source = try draft.applying(to: "{}")
        var reopened = DNS(profile: source)
        let rules = try block(source)["rules"] as? [Object]
        try expect(reopened.editable && reopened == draft && reopened.servers.last?.tag == "hosts-2" &&
                   reopened.final == "hosts" && rules?.count == 1 && rules?.first?["server"] as? String == "hosts-2" &&
                   rules?.first?["domain"] as? [String] == ["nas.test", "tv.test"], "自动生成的 Hosts 规则、标签或默认服务器错误")
        try expect(try reopened.applying(to: source) == source, "重复保存导致规则重复或改写原文")
        reopened.hosts.removeFirst()
        reopened.hosts[0].domain = "screen.test"
        reopened.final = "hosts-1"
        let renamed = try reopened.applying(to: source)
        try expect(DNS(profile: renamed) == reopened && !renamed.contains("tv.test") && !renamed.contains("nas.test"), "映射更新后仍有旧规则")
        reopened.hosts = []
        let cleared = try reopened.applying(to: renamed)
        let after = DNS(profile: cleared)
        try expect(try block(cleared)["rules"] == nil && after.servers == draft.servers && after.final == "hosts-1", "删除最后一条映射没有清理 Hosts")

        let legacy = #"{"dns":{"servers":[{"type":"hosts","tag":"local","predefined":{"nas.test":"192.0.2.4"}},{"type":"udp","tag":"up","server":"192.0.2.53"}]}}"#
        let migrated = try DNS(profile: legacy).applying(to: legacy)
        let legacyRules = try block(migrated)["rules"] as? [Object]
        try expect(legacyRules?.first?["server"] as? String == "local" && DNS(profile: migrated).final == "up", "未修复缺少路由的已有 Hosts 服务器")
        var only = DNS(profile: "{}")
        only.mode = .custom
        only.servers = [DNS.newHostsServer()]
        only.hosts = [.init(domain: "nas.test", addresses: ["192.0.2.4"])]
        only.final = "hosts"
        let single = try only.applying(to: "{}")
        only.hosts = []
        let removed = DNS(profile: try only.applying(to: single))
        try expect(removed.servers.isEmpty && removed.final == nil && removed.editable, "未清除已删除 Hosts 的默认引用")
        draft.hosts[0].domain = "*.example"
        try expect(draft.validationMessage?.contains("通配符") == true && (try? draft.applying(to: "{}")) == nil, "接受了无法解析的通配符")
        draft.hosts[0].domain = "TV.test."
        try expect(draft.validationMessage != nil, "规范化后重复的 Hosts 域名未被识别")
        for extra in [
            #"[{"domain":["nas.test"],"server":"up"}]"#,
            #"[{"domain":["other.test"],"server":"local"}]"#,
            #"[{"domain":"nas.test","server":"local"}]"#,
            #"[{"domain_suffix":["nas.test"],"server":"local"}]"#,
            #"[{"domain":["nas.test"],"server":"local","invert":true}]"#,
            #"[{"domain":["nas.test"],"server":"local"},{"server":"up"}]"#
        ] {
            let foreign = String(legacy.dropLast(2)) + ",\"rules\":" + extra + "}}"
            let locked = DNS(profile: foreign)
            try expect(!locked.editable && locked.reason != nil && (try? after.applying(to: foreign)) == nil, "覆盖了非托管 DNS 规则")
        }
    }
}
