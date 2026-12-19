import Foundation
import Logging

@MainActor protocol LocalProxy {
    var connected: Bool { get }
    var title: String { get }
    func start(_ config: HP_LocalSettings) async throws
    func reload(_ config: HP_LocalSettings) async throws
    func stop()
    func snapshot() async throws -> HP_Traffic
}

enum Page: String, CaseIterable {
    case overview = "概览", devices = "设备", connections = "连接", gateway = "家庭网关", profile = "代理配置", rules = "分流规则", logs = "诊断"
    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .devices: "laptopcomputer.and.iphone"
        case .connections: "point.3.connected.trianglepath.dotted"
        case .gateway: "network"
        case .profile: "doc.text"
        case .rules: "arrow.triangle.branch"
        case .logs: "waveform.path.ecg"
        }
    }
}

@MainActor final class HomeViewModel {
    private let gateway: GatewayTransport
    private let store: WorkspaceStore
    let tunnel: LocalProxy
    let isPreview: Bool
    private let log = Logger(label: "Home")
    private(set) var workspace = Workspace()
    private(set) var sampleTime = ProcessInfo.processInfo.systemUptime
    private(set) var status = HP_Status() {
        didSet { sampleTime = ProcessInfo.processInfo.systemUptime }
    }
    private(set) var connected = false
    private(set) var busy = false
    private var latestLocal = HP_Traffic()
    var localTraffic: HP_Traffic { tunnel.connected ? latestLocal : HP_Traffic() }
    private var syncFailed = false
    var needsApply: Bool {
        syncFailed || workspace.pendingBaseline != nil ||
            (connected && status.hasConfig && status.config != settings.wire)
    }
    private(set) var startupIssue = ""
    private(set) var foreground = true
    private var observing = false
    func setForeground(_ active: Bool) {
        guard !isPreview, foreground != active else { return }
        foreground = active
        if observing { observe() }
    }
    private var watchTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var lastRefresh = Date.distantPast
    private var subscriptionTask: Task<Void, Never>?
    var fetchingSubscription: Bool { subscriptionTask != nil }
    private var lastIssue = ""
    private var localIssue = ""
    private var actionInProgress = false
    private struct LocalPath: Equatable {
        let epoch: String
        let dns6: String
        var known: Bool { !epoch.isEmpty || !dns6.isEmpty }
    }
    private var appliedLocalPath: LocalPath?
    private var topologyTask: Task<Void, Never>?
    private var pathKey: LocalPath { LocalPath(epoch: status.linkEpoch, dns6: status.dns6) }
    private var localPathChanged: Bool {
        // A previously known interface disappearing must trigger a fresh
        // LocalProfile check, even when neither identifier is available now.
        let current = pathKey
        return appliedLocalPath != current && (current.known || appliedLocalPath?.known == true)
    }

    /// The Mac may have started its tunnel before the VM got its own DNS
    /// address. Only an actual path change warrants refreshing the exclusions.
    func reconcileLocalPath() async {
        guard !busy, !actionInProgress, connected, tunnel.connected, localPathChanged else { return }
        let key = pathKey
        actionInProgress = true
        busy = true
        defer { actionInProgress = false; busy = false; render?() }
        do {
            let settings = try await gateway.local()
            guard tunnel.connected else { return }
            try await tunnel.reload(settings)
            appliedLocalPath = key
            log.info("Local route exclusions updated")
        } catch {
            // An unsafe or stale exit must never take the household with it.
            tunnel.stop()
            appliedLocalPath = nil
            notify?("网口设置变化，本机代理已暂停。请检查家庭网关。")
        }
    }

    private func schedulePathCheck() {
        guard !isPreview, !busy, !actionInProgress, connected, tunnel.connected,
              localPathChanged, topologyTask == nil else { return }
        topologyTask = Task { [weak self] in
            guard let self else { return }
            let observed = self.pathKey
            await self.reconcileLocalPath()
            self.topologyTask = nil
            if self.pathKey != observed { self.schedulePathCheck() }
        }
    }
    var render: (() -> Void)?
    var problem: ((String) -> Void)?
    var notify: ((String) -> Void)?
    var forceRefresh: (() -> Void)?

    init(gateway: GatewayTransport, store: WorkspaceStore, tunnel: LocalProxy, preview: Bool = false) {
        self.isPreview = preview
        self.gateway = gateway; self.store = store; self.tunnel = tunnel
        do { workspace = try store.load() }
        catch { startupIssue = "本地配置无法读取，请检查文件。" }
    }
    var settings: GatewaySettings { workspace.settings }
    var running: Bool { connected && status.running }
    var homeRequested: Bool { connected && (status.desiredRunning || status.running) }
    var displayedSettings: HP_Settings {
        homeRequested && status.hasConfig ? status.config : settings.wire
    }
    var tags: [String] { (try? ProxyProfile(workspace.profile).tags) ?? [] }
    var serviceName: String {
        guard connected else { return "未连接" }
        if status.desiredRunning && !status.running { return "等待网口恢复" }
        if !status.running { return status.fault.isEmpty ? "已停止" : "启动失败" }
        if status.ready && status.hasTraffic && !status.traffic.running { return "代理未就绪" }
        return status.ready ? "运行中" : "等待就绪"
    }
    var reconnectNotice: String {
        if !connected || !status.running || !status.ready || !status.dhcpReady {
            return "已保存，请等 DHCP 恢复后再让设备重新连接。"
        }
        return "设置已保存，请在这台设备上重新连接网络。"
    }
    var dhcpName: String {
        guard connected else { return "状态未知" }
        if status.desiredRunning && !status.running && status.dhcpEnabled { return "等待恢复" }
        guard running else { return "未运行" }
        if !status.dhcpEnabled { return "已暂停" }
        return status.dhcpReady ? "分配中" : "等待就绪"
    }
    var devices: [DeviceRecord] {
        var saved = Set(settings.devices.keys)
        var records = status.devices.map { d -> DeviceRecord in
            saved.remove(d.mac)
            return DeviceRecord(mac: d.mac, hostname: d.hostname, ipv4: d.ipv4, ipv6: d.ipv6,
                                lastSeen: d.lastSeen, expires: d.expires, granted: d.granted,
                                seen4: d.seen4, seen6: d.seen6, advertised: d.advertised)
        }
        records += saved.map { DeviceRecord(mac: $0) }
        return records.sorted {
            if $0.lastSeen != $1.lastSeen { return $0.lastSeen > $1.lastSeen }
            return $0.mac < $1.mac
        }
    }

    func observe() {
        guard !isPreview else { return }
        observing = true
        watchTask?.cancel()
        watchTask = Task { [weak self, gateway] in
            while !Task.isCancelled {
                if FileManager.default.fileExists(atPath: "/var/run/dev.shisheng.homoproxy.gateway.sock") {
                    do {
                        if self?.foreground == true {
                            try await gateway.watch { [weak self] update in
                                if !Task.isCancelled { await self?.receive(update) }
                            }
                        } else {
                            let snapshot = try await gateway.status()
                            guard !Task.isCancelled else { return }
                            self?.receive(snapshot)
                            try await Task.sleep(for: .seconds(20))
                            continue
                        }
                    } catch is CancellationError { return }
                    catch { if Task.isCancelled { return } }
                }
                if Task.isCancelled { return }
                if self?.connected == true {
                    self?.connected = false
                    self?.notify?("家庭服务已断开")
                    self?.render?()
                }
                try? await Task.sleep(for: .seconds(self?.foreground == true ? 3 : 20))
            }
        }
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(self?.foreground == true ? 2 : 20))
                guard let self, !Task.isCancelled else { return }
                await self.refreshLocalTraffic()
                guard !Task.isCancelled else { return }
                if self.foreground { self.render?() }
                self.refreshSubscriptionIfDue()
            }
        }
    }

    func refreshLocalTraffic() async {
        guard tunnel.connected else {
            latestLocal = HP_Traffic()
            localIssue = ""
            return
        }
        guard foreground else { return }
        let issue: String
        do {
            let current = try await tunnel.snapshot()
            guard !Task.isCancelled, tunnel.connected else { return }
            latestLocal = current
            issue = current.dnsFailures >= 3 ? "本机 DNS 多次解析失败" :
                current.proxyFailures >= 3 ? "本机代理多次连接失败" : ""
        } catch {
            guard !Task.isCancelled else { return }
            latestLocal = HP_Traffic()
            issue = tunnel.connected ? "暂时无法读取本机代理状态。" : ""
        }
        if issue != localIssue && !issue.isEmpty { notify?(issue) }
        localIssue = issue
    }

    func receive(_ state: HP_Status) {
        guard !actionInProgress, !connected || state.revision >= status.revision else { return }
        status = state
        connected = true
        schedulePathCheck()
        if state.fault != lastIssue {
            if !state.fault.isEmpty { notify?(state.fault) }
            lastIssue = state.fault
        }
        render?()
    }
    func run(_ operation: @MainActor @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true; render?()
        Task {
            defer {
                self.busy = false
                self.schedulePathCheck()
                self.render?()
            }
            do { try await operation() }
            catch is CancellationError { return }
            catch {
                self.log.error("Control request failed")
                self.problem?(error.localizedDescription)
            }
        }
    }
    func connect() async throws {
        let value = try await gateway.status()
        receive(value)
    }
    private func request(_ next: Workspace) async throws -> HP_Status {
        let profile = try ProxyProfile(next.profile)
        try profile.validateReferences(next.settings)
        var change = HP_Change()
        change.config = try next.settings.validated().wire
        change.singBox = profile.json
        change.revision = status.revision
        return try await gateway.apply(change)
    }

    @discardableResult
    func save(_ next: Workspace, startingGateway: Bool = false) async throws -> Bool {
        if !next.settings.port.isEmpty { _ = try next.settings.validated() }
        let profile = try ProxyProfile(next.profile)
        try profile.validateReferences(next.settings)
        if !next.subscription.isEmpty { _ = try Subscription.address(next.subscription) }
        let old = workspace
        let previous = old.pendingBaseline ?? Workspace.Applied(settings:old.settings,profile:old.profile)
        let previousMatches = !status.hasConfig || status.config == previous.settings.wire
        let oldRevision = status.revision
        let canSend = connected && !next.settings.port.isEmpty
        var committed = next
        committed.pendingBaseline = canSend ? nil : previous
        actionInProgress = true
        defer { actionInProgress = false; render?() }
        if canSend { status = try await request(next) }
        // The daemon leaves the revision unchanged only for an identical
        // Apply. Starting an already configured gateway must not depend on
        // the local extension answering a redundant reload beforehand.
        let syncLocal = !startingGateway || next != old || status.revision != oldRevision
        do {
            if canSend && syncLocal && tunnel.connected {
                try await tunnel.reload(gateway.local())
                appliedLocalPath = pathKey
            }
            try store.save(committed)
        } catch {
            // Never "roll back" to a local draft that the service did not
            // actually run. If its prior state is unknown, keep the warning.
            if canSend && (!previousMatches || previous.settings.port.isEmpty) { syncFailed = true }
            if canSend && previousMatches && !previous.settings.port.isEmpty {
                do {
                    var rollback = old
                    rollback.settings = previous.settings
                    rollback.profile = previous.profile
                    status = try await request(rollback)
                    if syncLocal && tunnel.connected {
                        try await tunnel.reload(gateway.local())
                        appliedLocalPath = pathKey
                    }
                } catch {
                    syncFailed = true
                    throw Validation.message("后台与本机未能同步，请重新应用配置。")
                }
            }
            throw error
        }
        workspace = committed
        syncFailed = false
        log.info("Settings saved")
        forceRefresh?()
        return canSend
    }
    func updateProfile(_ source: String, subscription: String, automatic: Bool, removeInbounds: Bool = false) async throws {
        var next = workspace
        if source != next.profile { next.previousProfile = next.profile }
        next.profile = source; next.subscription = subscription
        next.removeSubscriptionInbounds = removeInbounds && !subscription.isEmpty ? true : nil
        next.updated = Date(); next.autoUpdate = automatic && !subscription.isEmpty
        try await save(next)
    }
    /// HTTP may take tens of seconds. Only the final validated write owns
    /// the action lock, so stopping the gateway or DHCP never waits on a URL.
    func refreshSubscriptionIfDue(
        fetch: @escaping @Sendable (String) async throws -> String = { try await Subscription.fetch($0) }
    ) {
        guard !isPreview, subscriptionTask == nil, connected, !settings.port.isEmpty,
              !busy, !needsApply, workspace.autoUpdate, !workspace.subscription.isEmpty,
              Date().timeIntervalSince(max(workspace.updated ?? .distantPast, lastRefresh)) >= 3600 else { return }
        lastRefresh = Date()
        let original = workspace
        let revision = status.revision
        subscriptionTask = Task { [weak self] in
            defer { self?.subscriptionTask = nil }
            do {
                let source = try await fetch(original.subscription)
                guard let self, !Task.isCancelled, self.connected, !self.busy, !self.actionInProgress,
                      self.status.revision == revision, self.workspace == original, !self.needsApply else { return }
                let approved = original.removeSubscriptionInbounds == true
                let ready = try ProxyProfile(source).prepared(removingInbounds: approved)
                self.run {
                    guard self.connected, self.status.revision == revision, self.workspace == original,
                          !self.needsApply else { return }
                    try await self.updateProfile(ready.text, subscription: original.subscription,
                                                 automatic: true, removeInbounds: approved)
                }
            } catch {
                guard let self, !Task.isCancelled, self.workspace == original, self.status.revision == revision else { return }
                self.notify?("订阅更新失败，已保留原配置。")
            }
        }
    }
    func command(_ op: HP_Action.Operation, confirmed: Bool = false) async throws {
        if !connected { try await connect() }
        if op == .enableDhcp && needsApply {
            throw Validation.message("本机与后台设置不同。请在家庭网关中核对并保存后再启用 DHCP。")
        }
        if op == .start {
            _ = try settings.validated()
            guard try await save(workspace, startingGateway: true) else { throw Validation.message("请先保存家庭网关配置。") }
        }
        guard connected else { throw Validation.message("家庭服务尚未连接。") }
        actionInProgress = true
        defer {
            actionInProgress = false
            schedulePathCheck()
            render?()
        }
        var action = HP_Action()
        action.revision = status.revision
        action.operation = op
        action.confirmed = confirmed
        status = try await gateway.action(action)
        log.info("Service state updated")
    }
    func startLocal() async throws {
        if !connected { try await connect() }
        _ = try settings.validated()
        try await save(workspace)
        // Receipt of a new status is allowed while activation or user
        // approval is pending. Only stamp the path we actually requested.
        let requestedPath = pathKey
        try await tunnel.start(gateway.local())
        appliedLocalPath = requestedPath
        schedulePathCheck()
    }
}
