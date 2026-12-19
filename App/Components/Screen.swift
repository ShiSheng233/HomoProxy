import AppKit

@MainActor class Screen: NSViewController {
    let model: HomeViewModel
    let navigate: (Page) -> Void
    let scroll = NSScrollView()
    var usesWindowCanvas = false
    var titleActions: [NSButton] = []
    private let document = Flipped()
    private var mainStack: NSStackView?
    final class Flipped: NSView { override var isFlipped: Bool { true } }

    init(_ model: HomeViewModel, _ navigate: @escaping (Page) -> Void) {
        self.model = model; self.navigate = navigate
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }
    override func loadView() {
        let tab: Page
        switch self {
        case is OverviewScreen: tab = .overview
        case is DevicesScreen: tab = .devices
        case is GatewayScreen: tab = .gateway
        case is ConnectionsScreen: tab = .connections
        case is RulesScreen: tab = .rules
        case is LogScreen: tab = .logs
        default: tab = .profile
        }
        view = usesWindowCanvas ? NSView() : AmbientCanvas(page:tab)
        view.wantsLayer = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = true
        view.addPinned(scroll)
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor)
        ])
        render(force: true)
    }
    func display(_ views: [NSView]) {
        mainStack?.removeFromSuperview()
        let stack = UI.column(views, spacing: 16)
        document.addPinned(stack, inset: 24)
        mainStack = stack
    }
    func render(force: Bool) { }
    func save(_ workspace: Workspace, success: String? = nil) {
        let model = model
        model.run {
            let applied = try await model.save(workspace)
            if let success { UI.message(applied ? success : "已保存在本机，启动家庭服务后生效。") }
        }
    }
    func refresh() { render(force: true) }
}
