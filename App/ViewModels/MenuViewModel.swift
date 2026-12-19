import Foundation

/// The main window, app menus and status item must agree on the next operation.
struct MenuViewModel: Equatable {
    let gatewayTitle: String
    let dhcpTitle: String
    let tunnelTitle: String
    let dhcpAllowed: Bool
    let icon: String
    let summary: String

    init(connected: Bool, running: Bool, ready: Bool, dhcp: Bool, tunnel: Bool, fault: String) {
        gatewayTitle = running && connected ? "停止家庭服务" : "启动家庭服务"
        dhcpTitle = dhcp ? "暂停 DHCP" : "启用 DHCP"
        tunnelTitle = tunnel ? "停止本机代理" : "启动本机代理"
        dhcpAllowed = connected && running && (ready || dhcp)
        if !connected { icon = "network.slash"; summary = "家庭服务未连接" }
        else if !fault.isEmpty { icon = "exclamationmark.triangle"; summary = "网关异常" }
        else if !running { icon = "network"; summary = "家庭服务已停止" }
        else if !ready { icon = "clock"; summary = "网关启动中" }
        else { icon = "network"; summary = "网关运行中" }
    }
}

extension HomeViewModel {
    var menu: MenuViewModel {
        MenuViewModel(connected: connected, running: status.running, ready: status.ready, dhcp: status.dhcpEnabled,
                      tunnel: tunnel.connected, fault: status.fault)
    }
}
