# HomoProxy 与三种家庭网络方案

**HomoProxy 的使用方式最接近 Surge Mac 的 VM 网关模式。** 例如，电视和打印机都向 Mac 领取地址。电视用“影音”策略组，打印机直接走主路由器。Mac 自己可使用另一条规则，关闭本机代理也能保留家庭网关。

HomoProxy 一栏依据当前源码和[离线家庭网络用例](../Gateway/internal/engine/household_test.go)。其他产品依据官方文档和源码。“未核实”表示公开资料不足以确认。未在真实家庭网络中比较速度或稳定性。

## 家庭设备与日常操作

| 使用场景 | HomoProxy | Surge Mac | sing-box for Apple 的 macOS 版 | OpenWrt 路由器 |
| --- | --- | --- | --- | --- |
| 分配地址 | 单个有线网口。VM 用独立 IPv4 [提供 DHCP](../Gateway/internal/lan/dhcp.go)，支持固定和排除地址，发现其他 DHCP 时停发。新设备默认直连 | [可逐台接管](https://kb.nssurge.com/surge-knowledge-base/zh/guidelines/gateway)，也可让新设备默认走网关 | [官方说明了网络共享](https://sing-box.sagernet.org/en/docs/configuration/shared/neighbor/)，未核实独立 VM 网关和家庭 DHCP 服务 | [odhcpd](https://git.openwrt.org/project/odhcpd/tree/README.md) 可按接口配置 DHCPv4、DHCPv6 和固定租约 |
| IPv6 | 主路由提供前缀。仅向选中设备[发送或撤回网关和 DNS 设置](../Gateway/internal/lan/ipv6.go)。设备页区分“已通知”和“已生效” | [可按设备通告](https://manual.nssurge.com/features/gateway.html)，也可保留原 DHCP，单独接管部分设备的 IPv6 | [本机 TUN 支持 IPv6](https://sing-box.sagernet.org/en/docs/clients/apple/features/)，未核实同类逐设备通告 | 可发送或中继 IPv6 路由通告，也可通过 DHCPv6 分配地址 |
| 选择出口 | 每台接管设备可[指定独立节点、策略组或跟随全局](../App/Components/DeviceInspector.swift)。支持域名和 IP 例外 | [按来源 IP、设备名或 MAC 匹配](https://manual.nssurge.com/rules/source-and-port.html) | [独立版可读取 MAC 和主机名](https://sing-box.sagernet.org/en/docs/configuration/shared/neighbor/)，App Store 版受限 | 选装 [pbr](https://git.openwrt.org/feed/packages/tree/net/pbr/README.md)，可按 MAC、IP 或域名选择外网线路或 VPN |
| 查看连接 | [连接路径](../App/Views/TracePanel.swift)列出命中规则、策略组选择和最终节点。本机与网关分开查看 | [可解释规则和策略组选择](https://manual.nssurge.com/tools/cli.html)，并按设备和策略查看日、月用量 | [仪表板](https://sing-box.sagernet.org/en/docs/clients/general/)展示流量、连接和策略组 | 选装 [nlbwmon](https://github.com/jow-/nlbwmon)，可按 MAC、IP 和月份记录流量 |
| 管理配置 | 本机与网关共用 sing-box 配置，分别启停。可导入本地 JSON、更新 HTTPS 订阅、恢复上次配置，或从[菜单栏](../App/ViewModels/MenuViewModel.swift)切换设备接管和手动组节点 | VM 服务其他设备，增强模式可处理本机。支持[托管配置](https://manual.nssurge.com/profile/managed-profile.html) | [通过 Network Extension 运行内核](https://github.com/SagerNet/sing-box-for-apple/blob/be83252ecb69b621f701052ecc5a2459272f301c/Library/Network/ExtensionProvider.swift)，[菜单栏可切换配置与节点](https://github.com/SagerNet/sing-box-for-apple/blob/be83252ecb69b621f701052ecc5a2459272f301c/MacLibrary/StatusBarController.swift#L438-L465) | 可用 [LuCI 网页](https://git.openwrt.org/feed/packages/tree/net/pbr/README.md)管理分流。路由器选线路与 Mac 选代理节点用途不同 |
| 故障恢复 | [本机诊断](../App/Views/LogScreen.swift)显示近期 DNS 和代理错误、故障记录及恢复指南。Mac 断电后需从主路由器恢复 DHCP | [远程仪表板](https://manual.nssurge.com/tools/dashboard.html)可查看请求、DNS 缓存和设备。[事件记录](https://manual.nssurge.com/tools/logbook.html)默认保留七天 | [服务日志](https://sing-box.sagernet.org/en/docs/clients/apple/features/)可排查本机代理故障 | [LuCI 支持备份及恢复配置](https://github.com/openwrt/luci/blob/master/modules/luci-mod-system/htdocs/luci-static/resources/view/system/flash.js)。独立路由器不依赖 Mac 开机 |

## 使用时要留意什么

- **切换节点。** 只切换一个手动策略组，设备地址归属和其他设置不变时，无需重启代理。[离线用例](../Gateway/internal/engine/selector_test.go)中，已有 TCP 连接沿用旧节点，新连接使用新节点。共用该组的设备都会受影响，只想改变电视的出口时可为它单独选节点。修改设备规则、地址重新分给其他设备或配置要求中断连接时，[旧连接可能断开](../Gateway/internal/control/session.go)。
- **追溯规则。** [连接记录](../Gateway/internal/engine/trace_test.go)保留建立连接时的选择，切换节点后仍可查看原路径。配置规则能定位到原始序号。[复杂条件和规则集](../Gateway/internal/profile/trace.go)只显示类别，无法定位规则集内的具体条目。
- **同时开启本机代理和 VM 网关。** 两者均从[选定的有线网口](../Gateway/internal/engine/port.go)上网。[本机隧道](../SystemExtension/TunnelLayout.swift)排除家庭网段，[网关排除 Mac 自身地址](../Gateway/internal/lan/host.go)。关闭家庭 IPv6 接管后，[本机代理仍处理 IPv6](../Gateway/internal/profile/networks_test.go)。[路由器优先级和设备兼容性](https://kb.nssurge.com/surge-knowledge-base/zh/technotes/ipv6-ra)仍可能导致家庭设备直连。

HomoProxy 仅统计经过自身的流量。本机和网关[共用一个 sing-box](../Gateway/internal/control/mac.go)，[合计保留最近 128 条连接](../Gateway/internal/engine/stats.go)，按来源分开查看。退出管理界面后，家庭网关可继续运行，[订阅检查](../App/ViewModels/HomeViewModel.swift)会暂停。当前离线用例无法确认真实网口、系统网络扩展与家庭设备同时运行时的表现。
