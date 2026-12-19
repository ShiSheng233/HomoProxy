import Foundation

/// The main window, app menus and status item must agree on the next operation.
struct MenuViewModel: Equatable {
    let gatewayTitle: String
    let dhcpTitle: String
    let tunnelTitle: String
    let dhcpAllowed: Bool
    let icon: String
    let summary: String

    init(connected: Bool, running: Bool, ready: Bool, dhcp: Bool, tunnel: Bool, fault: String,
         desiredRunning: Bool = false, needsApply: Bool = false) {
        let recovering = connected && desiredRunning && !running
        gatewayTitle = recovering ? "停止并取消恢复" : running && connected ? "停止家庭服务" : "启动家庭服务"
        dhcpTitle = dhcp ? "暂停 DHCP" : "启用 DHCP"
        tunnelTitle = tunnel ? "停止本机代理" : "启动本机代理"
        dhcpAllowed = connected && (dhcp || (running && ready && !needsApply))
        if !connected { icon = "network.slash"; summary = "家庭服务未连接" }
        else if recovering { icon = "clock"; summary = "等待网关恢复" }
        else if !fault.isEmpty { icon = "exclamationmark.triangle"; summary = "网关异常" }
        else if !running { icon = "network"; summary = "家庭服务已停止" }
        else if !ready { icon = "clock"; summary = "网关启动中" }
        else { icon = "network"; summary = "网关运行中" }
    }
}

extension HomeViewModel {
    var menu: MenuViewModel {
        MenuViewModel(connected: connected, running: status.running, ready: status.ready, dhcp: status.dhcpEnabled,
                      tunnel: tunnel.connected, fault: status.fault,
                      desiredRunning: status.desiredRunning, needsApply: needsApply)
    }
}

struct DeviceShortcut {
    let id: String
    let title: String
    let selected: Bool
    let icon: String
}

extension HomeViewModel {
    var deviceShortcuts: [DeviceShortcut] {
        let list = devices
        let counts = Dictionary(grouping:list) { $0.title(settings.devices[$0.mac] ?? Policy()) }
        return list.map { device in
            let policy = settings.devices[device.mac] ?? Policy()
            let title = device.title(policy)
            let suffix = counts[title, default: []].count > 1 ? " (\(device.ipv4.isEmpty ? device.mac : device.ipv4))" : ""
            return DeviceShortcut(id:device.mac,title:String(title.prefix(36)) + suffix,selected:policy.managed,icon:policy.icon)
        }
    }

    var manualGroups: [HP_Group] {
        let traffic = running ? status.traffic : localTraffic
        return traffic.groups.filter { $0.type == "selector" && !$0.candidates.isEmpty }
    }

    func toggleDevice(_ id: String) async throws -> String {
        guard connected, let shortcut = deviceShortcuts.first(where: { $0.id == id }) else {
            throw Validation.message("设备状态已更改，请重新选择。")
        }
        var next = workspace
        next.settings.devices[id,default:Policy()].managed = !shortcut.selected
        try await save(next)
        return reconnectNotice
    }

    func selectNode(group: String, node: String) async throws {
        guard connected, let options = manualGroups.first(where:{ $0.tag == group }), options.candidates.contains(node) else {
            throw Validation.message("节点不可用，请刷新策略组。")
        }
        var next = workspace
        next.settings.selections[group] = node
        try await save(next)
    }
}
