// Standalone, offscreen preview renderer. No AppDelegate, status item, live
// LocalTunnel, daemon startup, capture permission or desktop screenshots.
import AppKit
import QuartzCore

extension NSApplication {
    @MainActor var manager: AnyPreviewActions? { nil }
}
@MainActor final class AnyPreviewActions {
    func toggleDHCP() { preconditionFailure("No service controls in previews") }
    func toggleTunnel() { preconditionFailure("No service controls in previews") }
}

#if DEBUG
@main @MainActor enum RenderGallery {
    static func png(_ view: NSView, scale: CGFloat) throws -> Data {
        view.layoutSubtreeIfNeeded()
        let size = view.bounds.size
        guard size.width > 100, size.height > 100, let bitmap = NSBitmapImageRep(
            bitmapDataPlanes:nil,pixelsWide:Int(size.width * scale),pixelsHigh:Int(size.height * scale),
            bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0) else {
            throw Validation.message("无法生成预览。")
        }
        bitmap.size = size
        view.cacheDisplay(in:view.bounds,to:bitmap)
        guard let data = bitmap.representation(using:.png,properties:[:]) else { throw Validation.message("无法导出 PNG。") }
        return data
    }

    static func export(_ view: NSView, into directory: URL, name: String, scale: CGFloat = 1.5) throws {
        let data = try png(view, scale: scale)
        let size = view.bounds.size
        try data.write(to:directory.appending(path:name+".png"),options:.atomic)
        print("\(name) \(Int(size.width)) × \(Int(size.height))")
    }

    static func settle(_ window:NSWindow) {
        for _ in 0..<4 {
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until:Date(timeIntervalSinceNow:0.03))
        }
    }

    /// Verify the background itself, independently of time labels, graph
    /// samples, foreground controls, and the system window material.
    static func verifyPageTints(_ appearance: NSAppearance) throws {
        var routes = TabTransition.Routes()
        var previous: [Page: TabTransition.Arc] = [:]
        for step in 0..<200 {
            let tab: Page = step.isMultiple(of:2) ? .devices : .overview
            let from = CGPoint(x: -0.14, y: step.isMultiple(of:2) ? 0.14 : 0.2)
            let to = CGPoint(x: -0.14, y: step.isMultiple(of:2) ? 0.2 : 0.14)
            let arc = routes.next(for:tab, from:from, to:to)
            // The drop leaves the old row and lands on the new one.
            guard arc.center(0) == from, abs(arc.center(1).x - to.x) < 0.0001, abs(arc.center(1).y - to.y) < 0.0001 else {
                throw Validation.message("切换颜色没有从侧栏的行出发或落在所选行。")
            }
            if let old = previous[tab] {
                guard abs(old.reach-arc.reach) > 0.04 || abs(old.bend-arc.bend) > 0.1 else {
                    throw Validation.message("返回同一页面的路径重复。")
                }
            }
            for i in 0...20 {
                let point = arc.center(CGFloat(i) / 20)
                guard (-0.4...0.45).contains(point.x), (-0.2...1.2).contains(point.y) else {
                    throw Validation.message("切换颜色超出了侧栏附近的范围。")
                }
            }
            // No flash: the drop never exceeds its hold strength and the
            // field never jumps between consecutive frames.
            let move = TabTransition(arc: arc, start: .init(tint: PageTint(.overview, dark: false)),
                                     destination: PageTint(tab, dark: false))
            var last: CGFloat = 0
            for i in 1..<60 {
                let strength = move.frame(at: Double(i) / 60).drop?.strength ?? 0
                guard strength <= 0.62, abs(strength - last) < 0.12 else {
                    throw Validation.message("切换颜色出现闪烁。")
                }
                last = strength
            }
            previous[tab] = arc
        }
        let canvas = AmbientCanvas()
        let holder = NSWindow(contentRect:NSRect(x:0,y:0,width:360,height:200),
                              styleMask:.borderless,backing:.buffered,defer:true)
        holder.appearance = appearance
        holder.isRestorable = false
        holder.contentView = canvas
        var captured: [Page:Data] = [:]
        func sample(_ page: Page) throws -> Data {
            canvas.change(to:page,animated:false)
            canvas.needsDisplay = true
            settle(holder)
            guard !holder.isVisible, canvas.isAtRest, canvas.subviews.isEmpty, canvas.layer?.animationKeys()?.isEmpty != false else {
                throw Validation.message("背景有额外的动画或视图。")
            }
            return try png(canvas,scale:1)
        }
        for page in Page.allCases {
            let first = try sample(page)
            let idle = try sample(page)
            guard first == idle, !captured.values.contains(first) else {
                throw Validation.message("页面颜色变化，或与其他页面重复。")
            }
            captured[page] = first
        }
        for page in Page.allCases {
            let returned = try sample(page)
            guard captured[page] == returned else { throw Validation.message("再次进入页面后背景不同。") }
        }
        for page in Page.allCases where page != .devices {
            canvas.beginSample(to:page)
            canvas.sample(at:0.4)
            let interrupted = try png(canvas,scale:1)
            guard captured[page] != interrupted else { throw Validation.message("页面切换缺少颜色过渡。") }
            canvas.beginSample(to:.devices)
            guard try png(canvas,scale:1) == interrupted else {
                throw Validation.message("快速切换时背景未从上一帧继续。")
            }
            canvas.sample(at:1)
            guard canvas.isAtRest, try png(canvas,scale:1) == captured[.devices] else {
                throw Validation.message("切换结束后背景仍在变化。")
            }
        }
        print("\(appearance.name.rawValue) 下 \(captured.count) 个页面的背景在停留和返回时完全一致。")
    }

    /// Resize the same hidden window in both directions. The viewport must
    /// take the entire height delta; neither the header nor row heights grow.
    static func verifyListLayout(_ window: NSWindow, page: Page) throws {
        func childScreen(_ vc: NSViewController?) -> Screen? {
            if let screen = vc as? Screen { return screen }
            for child in vc?.children ?? [] {
                if let screen = childScreen(child) { return screen }
            }
            return nil
        }
        guard let screen = childScreen(window.contentViewController), screen.model.isPreview else {
            throw Validation.message("找不到列表页面。")
        }
        let view = screen.view
        guard let header = view.subviews.first, let body = view.subviews.last, header !== body else {
            throw Validation.message("列表和筛选栏没有分开。")
        }
        let cards = ([body] + body.subviews).compactMap { $0 as? Surface }.filter { !$0.isHidden }
        guard cards.count == (page == .devices ? 2 : 1) else { throw Validation.message("列表卡片数量错误。") }
        var fixedHeight: CGFloat?
        var heights: [Int] = []
        for size in [NSSize(width:860,height:555), NSSize(width:1320,height:900), NSSize(width:1056,height:602)] {
            window.setContentSize(size)
            settle(window)
            let safe = view.safeAreaRect
            let gaps = [body.frame.minX-safe.minX, safe.maxX-body.frame.maxX, body.frame.minY-safe.minY,
                        safe.maxY-header.frame.maxY]
            let extra = safe.height - body.frame.height
            guard !window.isVisible, gaps.allSatisfy({ abs($0-24) <= 1 }),
                  abs(header.frame.minY-body.frame.maxY-16) <= 1,
                  abs((fixedHeight ?? extra) - extra) <= 1,
                  cards.allSatisfy({ abs($0.frame.height-body.frame.height) <= 1 }) else {
                throw Validation.message("\(page.rawValue)列表留白检查失败，窗口 \(size)，间距 \(gaps)，卡片 \(body.frame)。")
            }
            fixedHeight = extra
            heights.append(Int(body.frame.height))
        }
        guard heights[1] > heights[0] + 300 else { throw Validation.message("放大窗口时表格未跟随拉伸。") }
        print("\(page.rawValue)卡片高度 \(heights)，左右和底部间距均为 24 点。")
        try verifyListActions(screen, header:header, body:body)
    }

    static func find<T: NSView>(_ type:T.Type, in view:NSView) -> T? {
        if let candidate = view as? T { return candidate }
        for child in view.subviews {
            if let found = find(type,in:child) { return found }
        }
        return nil
    }
    static func verifyListActions(_ screen: Screen, header: NSView, body: NSView) throws {
        guard screen.model.isPreview, NSApp.activationPolicy() == .prohibited, screen.view.window?.isVisible == false,
              let table = find(NSTableView.self,in:body), let segment = find(NSSegmentedControl.self,in:header),
              let search = find(NSSearchField.self,in:header) else {
            throw Validation.message("离线列表控件不可用。")
        }
        func select(_ index:Int) throws {
            segment.selectedSegment = index
            guard segment.target === screen, segment.sendAction(segment.action,to:screen) else {
                throw Validation.message("分段控件未连接到对应页面。")
            }
        }
        func query(_ text:String) {
            search.stringValue = text
            search.delegate?.controlTextDidChange?(Notification(name:NSControl.textDidChangeNotification,object:search))
        }
        if screen is ConnectionsScreen {
            let count = table.numberOfRows
            guard count == 20 else { throw Validation.message("连接列表初始条数错误。") }
            table.moveColumn(0,toColumn:2)
            table.reloadData()
            func value(_ name:String) -> String? {
                let index = table.column(withIdentifier:.init(name))
                guard index >= 0 else { return nil }
                return (table.view(atColumn:index,row:0,makeIfNecessary:true) as? FlowCell)?.value.stringValue
            }
            guard value("来源") == "192.168.1.32", value("目标") == "video.example",
                  value("命中规则") == "例外规则 #1" else { throw Validation.message("连接列重排后错位。") }
            query("video.example")
            guard (1..<count).contains(table.numberOfRows) else { throw Validation.message("域名过滤不正确。") }
            try select(1)
            guard table.numberOfRows == 0 else { throw Validation.message("本机列表残留了家庭网关的连接。") }
            try select(0)
            query("")
            guard table.numberOfRows == count else { throw Validation.message("网关连接未恢复。") }
            print("已核对拖动列、按域名搜索及本机与网关切换。")
        } else if screen is DevicesScreen {
            try select(2)
            guard table.numberOfRows == 3 else { throw Validation.message("直连设备筛选错误。") }
            try select(1)
            guard table.numberOfRows == 5 else { throw Validation.message("接管设备筛选错误。") }
            query("192.168.1.116")
            guard table.numberOfRows == 1, table.selectedRow == 0 else { throw Validation.message("设备搜索未选中唯一结果。") }
            query("no-such-device.invalid")
            guard table.numberOfRows == 0, table.selectedRow == -1 else { throw Validation.message("空结果沿用了设备选择。") }
            query("")
            try select(0)
            guard table.numberOfRows == 8 else { throw Validation.message("设备列表未恢复。") }
            print("已核对设备筛选、按地址搜索、空结果和恢复。")
        }
    }

    /// Sample the real view hierarchy on a synthetic clock. Never order the
    /// window on screen, run the application delegate, or load the user's store.
    static func motion(in directory: URL) throws {
        let fps = 25
        let transitionFrames = Int((Double(fps) * TabTransition.duration).rounded(.up))
        let pages: [Page] = [.devices, .overview, .devices, .connections, .profile, .overview]
        let manifest = directory.appending(path: "motion.txt")
        try Data("rendering\n".utf8).write(to: manifest, options: .atomic)
        guard NSApp.activationPolicy() == .prohibited, let theme = NSAppearance(named: .aqua) else {
            throw Validation.message("无法进入离屏预览模式。")
        }
        NSApp.appearance = theme
        let model = HomeViewModel.preview(.ready)
        guard model.isPreview else { throw Validation.message("仅允许使用模拟数据。") }
        let host = MainWindow(model: model)
        guard let window = host.window, !window.isVisible else { throw Validation.message("需要离屏预览窗口。") }
        window.isRestorable = false
        window.appearance = theme
        window.setContentSize(NSSize(width: 1056, height: 770))
        host.show(.overview)
        settle(window)
        var index = 0
        var size: NSSize?

        @MainActor func capture() throws -> Data {
            guard model.isPreview, NSApp.activationPolicy() == .prohibited,
                  !window.isVisible, !window.isKeyWindow, let content = window.contentView else {
                throw Validation.message("无法确认预览仍处于离屏模式。")
            }
            let frame = content.superview ?? content
            frame.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            if let size, size != frame.bounds.size { throw Validation.message("切换页面时窗口尺寸发生变化。") }
            size = frame.bounds.size
            return try png(frame, scale: 1.5)
        }

        func write(_ image: Data, copies: Int = 1) throws {
            for _ in 0..<copies {
                let filename = String(format: "frame-%04d.png", index)
                try image.write(to: directory.appending(path: filename), options: .atomic)
                index += 1
            }
        }

        let opening = try capture()
        try write(opening, copies: fps)
        for destination in pages {
            host.beginSample(to:destination)
            settle(window)
            var finalFrame = Data()
            for sample in 0..<transitionFrames {
                try autoreleasepool {
                    // Center each exposure in its frame interval, with the
                    // last sample explicitly settled at the destination.
                    let time = (Double(sample) + 0.5) / Double(fps)
                    let fraction = sample == transitionFrames - 1 ? 1.0 : min(1, time / TabTransition.duration)
                    host.sampleTransition(at: fraction)
                    finalFrame = try capture()
                    try write(finalFrame)
                }
            }
            try write(destination == .overview ? opening : finalFrame, copies: 18)
            guard destination == .profile else { continue }
            // Assert that the real control reflows its layout, including after
            // reversing. A fade with an empty strip would fail this check.
            let full = host.samplePolicy(at:0)
            let half = host.samplePolicy(at:0.5)
            let closed = host.samplePolicy(at:1)
            let restored = host.samplePolicy(at:0)
            print("策略组高度 \(full) → \(half) → \(closed) → \(restored)")
            guard closed > 0, closed < half, half < full, abs(full - restored) <= 1,
                  abs(half - (closed + full)/2) <= 1 else {
                throw Validation.message("策略组展开和收起的高度不符合预期。")
            }
            for folding in [true,false] {
                for step in 1...7 {
                    let t = Double(step) / 7
                    _ = host.samplePolicy(at:folding ? t : 1-t)
                    finalFrame = try capture()
                    try write(finalFrame)
                }
                try write(finalFrame,copies:12)
            }
        }
        try Data("\(fps) \(index)\n".utf8).write(to: manifest, options: .atomic)
        print("已导出 \(index) 帧，\(fps) fps，\(Double(index) / Double(fps)) 秒。")
        withExtendedLifetime(host) {}
    }

    static func main() throws {
        let args = CommandLine.arguments
        let wantsMotion = args.count == 3 && args[2] == "--motion"
        guard args.count == 2 || wantsMotion else { throw Validation.message("用法为 RenderGallery <输出目录> [--motion]") }
        let dir = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        NSAnimationContext.current.duration = 0
        if wantsMotion {
            try motion(in: dir)
            return
        }
        let pages:[(Page,PreviewState,String)] = [
            (.overview,.ready,"01-overview"),(.devices,.ready,"02-devices"),(.connections,.ready,"03-connections"),
            (.gateway,.ready,"05-gateway"),(.profile,.ready,"06-profile"),(.rules,.ready,"07-rules"),
            (.logs,.conflict,"08-diagnostics"),(.overview,.conflict,"12-conflict"),(.overview,.inactive,"13-inactive")
        ]
        for dark in [false,true] {
            let appearance = NSAppearance(named:dark ? .darkAqua : .aqua)!
            let suffix = dark ? "-dark" : ""
            app.appearance = appearance
            try verifyPageTints(appearance)
            for (page,scene,name) in pages {
                try autoreleasepool {
                    let vm = HomeViewModel.preview(scene)
                    let host = MainWindow(model:vm)
                    guard let window=host.window, let content=window.contentView else { throw Validation.message("主窗口不可用。") }
                    window.appearance = appearance
                    window.isRestorable = false
                    let heights: [Page:CGFloat] = [.overview:scene == .conflict ? 764 : 700,.devices:770,.connections:602,.gateway:570,.profile:666,.rules:556,.logs:572]
                    window.setContentSize(NSSize(width:1056,height:heights[page] ?? 680))
                    host.show(page)
                    settle(window)
                    precondition(!window.isVisible)
                    try export(content.superview ?? content,into:dir,name:name+suffix)
                    if page == .connections {
                        let sheet = TracePanel(vm.status.traffic.connections[0])
                        let holder = NSWindow(contentViewController:sheet)
                        holder.appearance = appearance
                        holder.styleMask = [.borderless]
                        holder.setContentSize(sheet.preferredContentSize)
                        settle(holder)
                        try export(sheet.view.superview ?? sheet.view,into:dir,name:"04-trace"+suffix,scale:2)
                    }
                    if page == .overview && scene == .ready {
                        ToastCenter.shared.place("已保存网关设置", in: ToastCenter.shared.host ?? content)
                        settle(window)
                        try export(content.superview ?? content, into: dir, name: "11-toast" + suffix)
                    }
                    if page == .profile {
                        guard let status = find(TailscaleStatus.self, in: content), !status.isHidden,
                              vm.tailscaleNetworks.first?.report.regions.first?.code == "hkg" else {
                            throw Validation.message("缺少 Tailscale 网络状态预览。")
                        }
                        status.expandFirstForPreview()
                        settle(window)
                        window.setContentSize(NSSize(width:1056, height:max(700, status.fittingSize.height + 134)))
                        settle(window)
                        try export(content.superview ?? content, into: dir, name: "06-tailscale" + suffix)
                        do {
                            let sheet = DNSSheet(vm) { _ in }
                            sheet.usesWindowCanvas = true
                            sheet.preferredContentSize = NSSize(width: 760, height: 470)
                            let holder = NSWindow(contentViewController: sheet)
                            holder.appearance = appearance
                            holder.styleMask = [.borderless]
                            holder.setContentSize(sheet.preferredContentSize)
                            settle(holder)
                            try export(sheet.view.superview ?? sheet.view, into: dir, name: "14-dns" + suffix)
                            sheet.previewCustom()
                            settle(holder)
                            try export(sheet.view.superview ?? sheet.view, into: dir, name: "14-dns-custom" + suffix)
                        }
                        for native in [false, true] {
                            let draft = native ? HomeViewModel.preview(fileRouting: true) : vm
                            let sheet = ProfileScreen(draft) { _ in }
                            sheet.usesWindowCanvas = true
                            sheet.preferredContentSize = NSSize(width: 720, height: 600)
                            let holder = NSWindow(contentViewController: sheet)
                            holder.appearance = appearance
                            holder.styleMask = [.borderless]
                            holder.setContentSize(sheet.preferredContentSize)
                            settle(holder)
                            guard let editor = find(ProfileCodeView.self, in: sheet.view), editor.string == draft.workspace.profile,
                                  editor.locks.contains(where: { $0.path == "route" }) == !native,
                                  editor.locks.contains(where: { $0.path == "inbounds" }),
                                  editor.locks.contains(where: { $0.path == "route.auto_detect_interface" }) else {
                                throw Validation.message("配置原文或受管字段错误。")
                            }
                            let filename = native ? "09-file-routing" : "09-profile-sheet"
                            try export(sheet.view.superview ?? sheet.view, into: dir, name: filename + suffix)
                            let source = editor.string as NSString
                            let route = source.range(of: "video.example")
                            let managed = source.range(of: "auto_detect_interface")
                            guard !editor.permits([managed], replacements: ["invalid"]),
                                  editor.permits([route], replacements: ["example.net"]) == native else {
                                throw Validation.message("文件路由模式与实际编辑权限不一致。")
                            }
                        }
                    }
                    if page == .devices {
                        guard let devices = host.visibleScreen as? DevicesScreen,
                              let device = vm.devices.first(where: { vm.settings.devices[$0.mac]?.icon == "appletv" }) else {
                            throw Validation.message("设备设置缺少模拟设备。")
                        }
                        let form = devices.settingsSheet(for:device)
                        let holder = NSWindow(contentViewController: form)
                        holder.appearance = appearance
                        holder.styleMask = [.borderless]
                        holder.setContentSize(form.preferredContentSize)
                        settle(holder)
                        try export(form.view.superview ?? form.view, into: dir, name: "10-form" + suffix, scale: 2)
                    }
                    if page == .connections || page == .devices {
                        try verifyListLayout(window,page:page)
                    }
                    if page == .connections, let list = host.visibleScreen as? ConnectionsScreen {
                        for (name, rows) in [("03-connections-summary", IndexSet()), ("03-connections-inspector", IndexSet(integer: 0))] {
                            list.showInspectorForPreview(selecting: rows)
                            settle(window)
                            try export(content.superview ?? content, into: dir, name: name + suffix)
                        }
                        list.hideInspectorForPreview()
                        settle(window)
                    }
                    if page == .gateway {
                        let editor = GatewayEditor(model: vm)
                        let holder = NSWindow(contentViewController: editor)
                        holder.appearance = appearance
                        holder.styleMask = [.borderless]
                        holder.setContentSize(editor.preferredContentSize)
                        settle(holder)
                        try export(editor.view.superview ?? editor.view, into:dir,name:"05-editor"+suffix,scale:1.5)
                    }
                    withExtendedLifetime(host) {}
                }
            }
        }
    }
}
#else
@main enum RenderGallery { static func main() { } }
#endif
