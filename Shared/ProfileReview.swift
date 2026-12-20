import Foundation

/// The editor and the service request share one review. Dictionaries are used
/// only for inspecting options. Unchanged JSON comes straight from the source,
/// including key order, escape sequences, and the exact spelling of numbers.
struct ProfileReview: Sendable {
    struct Note: Sendable {
        let range: NSRange
        let path: String
        let reason: String
        let blocking: Bool
        let informational: Bool
        var locked: Bool { !blocking && !informational }
    }

    let notes: [Note]
    let effectiveJSON: String
    let tags: [String]
    let accessSummary: String?
    let routeLock: Note?

    private static let routeReason = "应用规则优先，原规则随后匹配。开启文件路由可编辑。"

    /// A deliberately empty local document uses sing-box's built-in direct
    /// outbound. An empty subscription response must not replace a profile.
    static func validateSubscription(_ source: String) throws {
        let text = try ProfileSource(source).json
        if let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            for key in ["outbounds", "endpoints"] {
                if let values = root[key] as? [[String: Any]], values.contains(where: { $0["type"] is String }) { return }
            }
            for key in ["dns", "route"] {
                guard let values = root[key] as? [String: Any] else { continue }
                for (name, value) in values {
                    if key == "route", Options.routeOptions.contains(name) || name == "find_neighbor" || name == "find_process" { continue }
                    switch value {
                    case is NSNull: continue
                    case let text as String where text.isEmpty: continue
                    case let items as [Any] where items.isEmpty: continue
                    case let object as [String: Any] where object.isEmpty: continue
                    default: return
                    }
                }
            }
        }
        throw Validation.message("订阅没有返回有效的出站、端点、DNS 或路由设置。")
    }

    init(_ source: String, fileRouting: Bool = false) throws {
        let parsed = try ProfileSource(source)
        var options = try Options(parsed.json)
        routeLock = parsed.fields.first(where: { $0.path == ["route"] }).map {
            Note(range: $0.range, path: "route", reason: Self.routeReason, blocking: false, informational: false)
        }
        var notes: [Note] = []
        var edits: [Edit] = []
        var skipUntil = 0
        for field in parsed.fields where field.range.location >= skipUntil {
            guard let action = options.action(for: field.path, fileRouting: fileRouting) else { continue }
            let reason: String
            var blocking = false
            var informational = false
            switch action {
            case .managed(let explanation):
                reason = explanation
                edits.append(Edit(range: field.range, replacement: nil))
                skipUntil = NSMaxRange(field.range)
            case .locked(let explanation):
                reason = explanation
            case .remap(let replacement):
                reason = "原 TUN 入口会映射到应用的 tun-in。"
                informational = true
                edits.append(Edit(range: field.range, replacement: replacement))
            case .block(let explanation):
                reason = explanation
                blocking = true
            case .inform(let explanation):
                reason = explanation
                informational = true
            }
            notes.append(Note(range: field.range, path: Options.label(field.path), reason: reason,
                              blocking: blocking, informational: informational))
        }
        self.notes = notes
        tags = options.tags
        accessSummary = options.accessSummary
        effectiveJSON = Edit.applying(edits, to: parsed.json)
    }

    /// Move protected spans through an AppKit edit without waiting for a
    /// complete parse. They remain protected while nearby JSON is unfinished.
    static func shiftedLocks(_ locks: [Note], ranges: [NSRange], lengths: [Int], size: Int) -> [Note]? {
        guard ranges.count == lengths.count else { return nil }
        var last = 0
        for range in ranges {
            guard range.location >= last, range.location <= size,
                  range.length >= 0, range.length <= size - range.location else { return nil }
            last = NSMaxRange(range)
        }
        var shifted: [Note] = []
        shifted.reserveCapacity(locks.count)
        for note in locks where note.locked {
            var range = note.range
            for (i, edit) in ranges.enumerated() {
                if edit.location >= NSMaxRange(note.range) { break }
                guard NSMaxRange(edit) <= note.range.location, edit.location != note.range.location else { return nil }
                range.location += lengths[i] - edit.length
            }
            shifted.append(Note(range: range, path: note.path, reason: note.reason, blocking: false, informational: false))
        }
        return shifted
    }

    /// Keep protection separate from the last successful parse. An edit can
    /// make the JSON invalid for several keystrokes or an entire IME session.
    struct Editing {
        enum Result: Equatable { case changed, replaced, refused(NSRange) }
        private(set) var text = ""
        private(set) var locks: [Note] = []
        private var route: Note?
        private var pending: Proposal?

        mutating func replace(with source: String) {
            self = Editing()
            text = source
        }

        mutating func install(_ review: ProfileReview) -> Bool {
            let updated = review.notes.filter(\.locked)
            // Delimiters placed around a locked field can turn it into a
            // comment or a string without intersecting its text. Do not drop
            // protection or apply the document in that state.
            if !locks.isEmpty {
                let protected = Set(updated.map(\.range))
                guard locks.allSatisfy({ protected.contains($0.range) }) else { return false }
            }
            pending = nil
            route = review.routeLock
            locks = updated
            return true
        }

        mutating func switchMode(fileRouting: Bool) {
            pending = nil
            if fileRouting {
                locks.removeAll { note in
                    note.path == "route" || (note.path.hasPrefix("route.") && Options.fileOptions.contains(String(note.path.dropFirst(6))))
                }
            } else if let route, !locks.contains(where: { $0.path == "route" }) {
                locks.insert(route, at: 0)
            }
        }

        mutating func propose(_ ranges: [NSRange], replacements: [String], wholeSelected: Bool) -> Bool {
            pending = nil
            let size = text.utf16.count
            if wholeSelected, size > 0, ranges == [NSRange(location: 0, length: size)], replacements.count == 1 {
                pending = Proposal(ranges: ranges, strings: replacements, locks: [], whole: true)
                return true
            }
            guard let moved = ProfileReview.shiftedLocks(locks, ranges: ranges, lengths: replacements.map { $0.utf16.count }, size: size) else {
                return false
            }
            pending = Proposal(ranges: ranges, strings: replacements, locks: moved, whole: false)
            return true
        }

        private struct Proposal {
            let ranges: [NSRange]
            let strings: [String]
            let locks: [Note]
            let whole: Bool

            // A delegate preflight is not a guarantee that this edit ran.
            // Never let an unrelated undo consume an old whole-paste permit.
            func matches(before: String, after: String) -> Bool {
                if whole { return strings[0].utf8.elementsEqual(after.utf8) }
                let expected = NSMutableString(string: before)
                for i in ranges.indices.reversed() { expected.replaceCharacters(in: ranges[i], with: strings[i]) }
                return expected.compare(after, options: .literal) == .orderedSame
            }
        }

        mutating func record(_ after: String) -> Result {
            defer { pending = nil }
            // Marked text can produce a storage callback and a delegate
            // notification for the same edit. Avoid another full UTF-16 diff.
            if pending == nil && text.utf8.elementsEqual(after.utf8) { return .changed }
            if let pending, pending.matches(before: text, after: after) {
                if pending.whole {
                    replace(with: after)
                    return .replaced
                }
                for i in pending.ranges.indices.reversed() {
                    moveRoute(pending.ranges[i], length: pending.strings[i].utf16.count)
                }
                locks = pending.locks
            } else if !locks.isEmpty || route != nil {
                // Undo and marked text may only report the completed edit.
                let old = Array(text.utf16), new = Array(after.utf16)
                var left = 0, tail = 0
                while left < min(old.count, new.count), old[left] == new[left] { left += 1 }
                while tail < min(old.count, new.count) - left, old[old.count - 1 - tail] == new[new.count - 1 - tail] {
                    tail += 1
                }
                let range = NSRange(location: left, length: old.count - left - tail)
                let length = new.count - left - tail
                guard let moved = ProfileReview.shiftedLocks(locks, ranges: [range], lengths: [length], size: old.count) else {
                    return .refused(range)
                }
                moveRoute(range, length: length)
                locks = moved
            }
            text = after
            return .changed
        }

        /// Track route bounds even while editable. Turning file routing off
        /// can then protect the current contents before the next valid parse.
        private mutating func moveRoute(_ edit: NSRange, length: Int) {
            guard let original = route, edit.location < NSMaxRange(original.range) else { return }
            let delta = length - edit.length
            var span = original.range
            if NSMaxRange(edit) <= span.location {
                span.location += delta
            } else {
                let end = max(NSMaxRange(span) + delta, edit.location + length)
                span.location = min(span.location, edit.location)
                span.length = end - span.location
            }
            route = span.length == 0 ? nil : Note(range: span, path: original.path, reason: original.reason,
                                                  blocking: false, informational: false)
        }
    }

    private enum Adjustment {
        case managed(String)
        case locked(String)
        case remap(String)
        case block(String)
        case inform(String)
    }

    private struct Edit {
        let range: NSRange
        let replacement: String?

        /// Edits are disjoint and in source order. Consume the following
        /// comma, or remove the last emitted comma for a final object member.
        static func applying(_ edits: [Edit], to text: String) -> String {
            guard !edits.isEmpty else { return text }
            let input = Array(text.utf16)
            var result: [UInt16] = []
            result.reserveCapacity(input.count)
            var cursor = 0
            for edit in edits {
                result.append(contentsOf: input[cursor..<edit.range.location])
                cursor = NSMaxRange(edit.range)
                if let replacement = edit.replacement {
                    result.append(contentsOf: replacement.utf16)
                    continue
                }
                while cursor < input.count, input[cursor] <= 32 { cursor += 1 }
                if cursor < input.count, input[cursor] == 44 {
                    cursor += 1
                } else {
                    while let last = result.last, last <= 32 { result.removeLast() }
                    if result.last == 44 { result.removeLast() }
                }
            }
            result.append(contentsOf: input[cursor...])
            return String(decoding: result, as: UTF16.self)
        }
    }

    private struct Options {
        typealias Object = [String: Any]
        let root: Object
        let tags: [String]
        let endpoints: [Object]
        let endpointTags: Set<String>
        let endpointDefault: Bool
        let tunnels: [String: Bool]
        var incoming = Set<String>()

        init(_ json: String) throws {
            guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object else {
                throw Validation.message("请选择 sing-box JSON 对象。")
            }
            self.root = root
            func list(_ key: String) throws -> [Object] {
                guard let value = root[key] else { return [] }
                guard let items = value as? [Object] else { throw Validation.message("\(key) 需要对象数组。") }
                return items
            }
            let outputs = try list("outbounds")
            endpoints = try list("endpoints")
            let final = ((root["route"] as? Object)?["final"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            endpointDefault = outputs.isEmpty && !endpoints.isEmpty && final == nil
            // sing-box assigns a zero-based tag in *each* list. Both lists
            // then share the same destination namespace.
            var names: [String] = []
            var seen = Set<String>()
            for items in [outputs, endpoints] {
                for (i, item) in items.enumerated() {
                    guard let type = item["type"] as? String, !type.isEmpty else {
                        throw Validation.message("出站和端点需要填写 type。")
                    }
                    guard item["tag"] == nil || item["tag"] is String || item["tag"] is NSNull else {
                        throw Validation.message("出站和端点名称需要使用字符串。")
                    }
                    let tag = Self.name(item, index: i)
                    guard seen.insert(tag).inserted else {
                        throw Validation.message("出站或端点名称重复。未命名的项目分别从 0 编号。")
                    }
                    names.append(tag)
                }
            }
            endpointTags = Set(names.suffix(endpoints.count))
            if outputs.isEmpty, final == nil || final == "direct", !seen.contains("direct") {
                names.append("direct")
            }
            tags = names
            var types: [String: Bool] = [:]
            for (index, item) in (root["inbounds"] as? [Object] ?? []).enumerated() {
                let tag = Self.name(item, index: index)
                // Duplicate tags cannot identify an unambiguous source.
                types[tag] = types[tag] == nil && (item["type"] as? String) == "tun"
            }
            tunnels = types
        }

        private static func name(_ item: Object, index: Int) -> String {
            let tag = item["tag"] as? String ?? ""
            return tag.isEmpty ? String(index) : tag
        }

        private static let sections: [String: String] = [
            "inbounds": "入口由家庭网关和本机代理提供。",
            "services": "应用不启动配置中的附加服务。",
            "experimental": "控制接口和缓存由应用管理。",
            "log": "日志由应用管理，可在诊断中查看。",
            "ntp": "使用 Mac 的系统时间。",
            "certificate_providers": "应用不启动额外的证书服务。",
            "network_namespaces": "网络环境由应用管理。"
        ]
        static let routeOptions: Set<String> = [
            "auto_detect_interface", "default_interface", "default_mark", "override_android_vpn",
            "default_network_strategy", "default_network_type", "default_fallback_network_type", "default_fallback_delay"
        ]
        static let fileOptions: Set<String> = [
            "find_neighbor", "default_network_type", "default_fallback_network_type", "default_fallback_delay"
        ]
        private static let bindings: Set<String> = [
            "bind_interface", "inet4_bind_address", "inet6_bind_address", "bind_address_no_port",
            "routing_mark", "network_strategy", "fallback_network_type", "tcp_multi_path"
        ]
        private static let endpointOptions: [String: String] = [
            "system": "WireGuard 在应用内运行，不创建系统网卡。",
            "system_interface": "端点在应用内运行，不创建系统网卡。",
            "system_interface_name": "端点不使用独立的系统网卡。",
            "system_interface_mtu": "端点不使用独立的系统网卡。",
            "listen_port": "端点使用应用分配的端口。",
            "relay_server_port": "应用不对外提供中继服务。",
            "relay_server_static_endpoints": "应用不对外提供中继服务。",
            "ssh_server": "应用不提供 SSH 服务。",
            "state_directory": "Tailscale 状态由应用单独保存。",
            "taildrop_directory": "应用不接收 Taildrop 文件。"
        ]
        private static let unavailable: Set<String> = [
            "process_name", "process_name_regex", "process_path", "process_path_regex", "user_id", "package_name",
            "package_name_regex", "wifi_ssid", "wifi_bssid", "source_hostname", "clash_mode"
        ]

        mutating func action(for path: [String], fileRouting: Bool) -> Adjustment? {
            guard let section = path.first, let key = path.last else { return nil }
            if path.count == 1 {
                if let reason = Self.sections[key] { return .managed(reason) }
                if key == "route", !fileRouting {
                    return .locked(ProfileReview.routeReason)
                }
                if key == "endpoints" && endpointDefault {
                    return .inform("仅配置端点时，未指定 route.final 的流量默认直连。")
                }
            }
            if section == "route", path.count == 2 {
                if fileRouting, Self.fileOptions.contains(key) { return nil }
                if Self.routeOptions.contains(key) { return .managed("出口网口在家庭网关中设置。") }
                if key == "find_neighbor" || key == "find_process" {
                    return .managed("设备识别由应用管理，可在设备中查看。")
                }
            }
            // HTTP header names and hosts mappings are data, even when a name
            // happens to match a reserved option such as "path".
            if path.contains("headers") || path.contains("extra_headers") || path.contains("predefined") { return nil }
            if section == "endpoints", path.count == 3, let index = Int(path[1]), endpoints.indices.contains(index) {
                let item = endpoints[index]
                if key == "tag", item[key] as? String == "tun-in" {
                    return .block("tun-in 是应用入口，请更换端点名称。")
                }
                if key == "tag", endpointDefault, item[key] as? String == "direct" {
                    return .block("端点与默认直连出口同名，请指定 route.final 或更换端点名称。")
                }
                if let type = item["type"] as? String, type == "wireguard" || type == "tailscale",
                   let reason = Self.endpointOptions[key] {
                    if key == "listen_port", item[key] as? Int == 0 { return nil }
                    return .managed(reason)
                }
            }
            if key == "inbound", (section == "route" || section == "dns"),
               path.count >= 4, path.count.isMultiple(of: 2),
               stride(from: 1, to: path.count - 1, by: 2).allSatisfy({ path[$0] == "rules" && Int(path[$0 + 1]) != nil }) {
                return inbound(value(at: path[...]))
            }
            if Self.inertFields.contains(key), Self.inert(key, value: value(at: path[...])) { return nil }
            if Self.bindings.contains(key), Self.isDialer(path) {
                return .managed("出口网口在家庭网关中设置。")
            }
            if Self.unavailable.contains(key) { return .block("无法按此条件匹配流量，请调整规则。") }
            if key == "path", let parent = value(at: path.dropLast()) as? Object,
               let kind = parent["type"] as? String, ["http", "https", "h3", "ws", "httpupgrade"].contains(kind) {
                return nil
            }
            if key == "path" || key == "dhcp_lease_files" || key.hasSuffix("_path") ||
               key.hasSuffix("_file") || key.hasSuffix("_directory") {
                return .block("应用不能读取配置指定的本地文件，请改用内嵌内容。")
            }
            switch key {
            case "plugin", "plugin_opts": return .block("应用不能运行外部插件。")
            case "netns", "network_namespace": return .block("配置引用了应用无法使用的网络命名空间。")
            case "override_address", "override_port", "port_mapping":
                return .block("应用不允许改写连接目标。")
            case "kernel_tx", "kernel_rx":
                return .block("请关闭系统内核 TLS 加速。")
            case "engine":
                let engine = value(at: path[...]) as? String
                if engine == "go" || (path.dropLast().last == "tls" && engine == "apple") { return nil }
                return .block("当前连接不支持此客户端引擎。")
            case "spoof", "spoof_method", "tls_spoof", "tls_spoof_method":
                return .block("此网络选项需要应用不具备的系统权限。")
            default: return nil
            }
        }

        private static let inertFields = bindings.union([
            "netns", "protect_path", "plugin", "plugin_opts", "kernel_tx", "kernel_rx", "override_address", "override_port", "engine"
        ])

        private static func inert(_ key: String, value: Any?) -> Bool {
            if value is NSNull { return true }
            switch key {
            case "bind_interface", "inet4_bind_address", "inet6_bind_address", "netns", "protect_path", "plugin", "plugin_opts",
                 "override_address", "engine":
                return value as? String == ""
            case "bind_address_no_port", "tcp_multi_path", "kernel_tx", "kernel_rx":
                guard let number = value as? NSNumber else { return false }
                return String(cString: number.objCType) == "c" && !number.boolValue
            case "routing_mark", "override_port":
                guard let number = value as? NSNumber else { return false }
                return String(cString: number.objCType) != "c" && number == 0
            case "fallback_network_type": return (value as? [Any])?.isEmpty == true
            default: return false
            }
        }

        private static func isDialer(_ path: [String]) -> Bool {
            if path.count == 3, ["endpoints", "outbounds", "http_clients"].contains(path[0]) { return true }
            if path.count == 4, path[0] == "dns", path[1] == "servers" { return true }
            return path.dropLast().last == "http_client"
        }

        private mutating func inbound(_ raw: Any?) -> Adjustment? {
            let names = (raw as? [String]) ?? (raw as? String).map { [$0] } ?? []
            let invalid = Adjustment.block("此规则引用的入口不可用，请改为 tun-in 或有效的端点。")
            guard !names.isEmpty else { return invalid }
            var mapped: [String] = []
            for name in names {
                if endpointTags.contains(name) {
                    guard tunnels[name] == nil else { return invalid }
                    incoming.insert(name)
                    mapped.append(name)
                } else if tunnels[name] ?? (name == "tun-in") {
                    mapped.append("tun-in")
                } else {
                    return invalid
                }
            }
            guard mapped != names else { return nil }
            if raw is String { return .remap(#""inbound":"tun-in""#) }
            guard let data = try? JSONEncoder().encode(mapped) else { return invalid }
            return .remap(#""inbound":"# + String(decoding: data, as: UTF8.self))
        }

        var accessSummary: String? {
            var lines: [String] = []
            var exitCount = 0, routeCount = 0, incomingCount = 0
            for (index, endpoint) in endpoints.enumerated() {
                let name = Self.name(endpoint, index: index)
                var capabilities: [String] = []
                if endpoint["type"] as? String == "tailscale" {
                    if let routes = endpoint["advertise_routes"] as? [Any], !routes.isEmpty {
                        routeCount += routes.count
                        let visible = routes.compactMap { Self.prefix($0 as? String) }.prefix(4)
                        let suffix = routes.count > visible.count ? "（共 \(routes.count) 个网段）" : ""
                        capabilities.append("发布 " + visible.joined(separator: "、") + suffix)
                    }
                    if endpoint["advertise_exit_node"] as? Bool == true {
                        exitCount += 1
                        capabilities.append("作为出口节点")
                    }
                }
                if incoming.contains(name) {
                    incomingCount += 1
                    capabilities.append("允许按规则主动连接")
                }
                if !capabilities.isEmpty {
                    let safe = name.utf8.count <= 64 && !name.lowercased().contains("tskey-") &&
                        name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || " -_.".unicodeScalars.contains($0) }
                    let label = safe ? name : "端点 \(index + 1)"
                    lines.append(label + "  " + capabilities.joined(separator: "，"))
                }
            }
            guard !lines.isEmpty else { return nil }
            if lines.count > 5 {
                let totals = "\(lines.count) 个端点，\(routeCount) 个网段，\(exitCount) 个出口节点，\(incomingCount) 个允许主动连接"
                return ([totals] + lines.prefix(4)).joined(separator: "\n")
            }
            return lines.joined(separator: "\n")
        }

        // The dialog must never echo arbitrary strings from an untrusted
        // subscription. Full CIDR validation is left to the service.
        private static func prefix(_ raw: String?) -> String? {
            guard let raw, raw.utf8.count <= 49 else { return nil }
            let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let mask = Int(parts[1]), String(mask) == parts[1] else { return nil }
            if parts[0].contains(":") {
                guard (0...128).contains(mask),
                      parts[0].utf8.allSatisfy({ $0 == 58 || $0 == 46 || (48...57).contains($0) ||
                          (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
            } else if !(0...32).contains(mask) || (try? IPv4(String(parts[0]))) == nil { return nil }
            return raw
        }

        private func value(at path: ArraySlice<String>) -> Any? {
            var current: Any = root
            for part in path {
                if let object = current as? Object, let next = object[part] {
                    current = next
                } else if let list = current as? [Any], let index = Int(part), list.indices.contains(index) {
                    current = list[index]
                } else { return nil }
            }
            return current
        }

        // Only schema names are safe to display. A user-supplied dictionary
        // key can itself contain a secret, URL, or file name.
        private static let labelKeys: Set<String> = [
            "outbounds", "endpoints", "route", "dns", "rules", "servers", "rule_set", "inbound", "tls", "tag",
            "transport", "http_client", "default_http_client", "find_neighbor", "find_process", "peers",
            "engine", "kernel_tx", "kernel_rx", "spoof", "spoof_method", "tls_spoof", "tls_spoof_method",
            "plugin", "plugin_opts", "netns", "network_namespace", "override_address", "override_port", "port_mapping",
            "path", "certificate", "certificate_path", "client_certificate_path", "client_key_path", "key_path",
            "private_key_path", "dhcp_lease_files", "initial_path", "protect_path", "ech", "config_path",
            "certificate_directory_path", "certificate_authority_path", "crl_path", "cache_path", "secret_path"
        ]
        static func label(_ path: [String]) -> String {
            var text = ""
            for part in path {
                if let index = Int(part), index >= 0, index < 2_097_152, String(index) == part {
                    text += "[\(index)]"
                    continue
                }
                let known = sections[part] != nil || endpointOptions[part] != nil || routeOptions.contains(part) ||
                    bindings.contains(part) || unavailable.contains(part) || labelKeys.contains(part)
                text += (text.isEmpty ? "" : ".") + (known ? part : "…")
            }
            return text
        }
    }
}
