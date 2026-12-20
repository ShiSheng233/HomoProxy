import AppKit

@MainActor class Screen: NSViewController {
    let model: HomeViewModel
    let navigate: (Page) -> Void
    private(set) lazy var scroll = NSScrollView()
    var usesWindowCanvas = false
    var titleActions: [NSButton] = []
    private lazy var document = Flipped()
    private var mainStack: NSStackView?
    private var listParts: [NSView] = []
    /// The page's search field, for ⌘F.
    var searchField: NSSearchField? { nil }
    /// Parts that land one after another when the page appears.
    var motionParts: [NSView] { listParts.isEmpty ? (mainStack?.arrangedSubviews.filter { !$0.isHidden } ?? []) : listParts }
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
        render(force: true)
        // Sheets open at their preferred size instead of shrinking to the
        // narrowest fitting layout; the user can still resize them.
        if usesWindowCanvas, preferredContentSize.width > 0 {
            for constraint in [view.widthAnchor.constraint(equalToConstant: preferredContentSize.width),
                               view.heightAnchor.constraint(equalToConstant: preferredContentSize.height)] {
                constraint.priority = .init(760)
                constraint.isActive = true
            }
        }
    }

    /// Lists own their scrollers. Keep search controls on screen and give the
    /// whole remaining safe area to the list, including after a window resize.
    func displayList(header: NSView, body: NSView) {
        let safe = view.safeAreaLayoutGuide
        header.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)
        view.addSubview(body)
        listParts = [header, body]
        header.setContentHuggingPriority(.required, for: .vertical)
        header.setContentCompressionResistancePriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo:safe.leadingAnchor, constant:Inset.page),
            header.trailingAnchor.constraint(equalTo:safe.trailingAnchor, constant:-Inset.page),
            header.topAnchor.constraint(equalTo:safe.topAnchor, constant:Inset.page),
            header.heightAnchor.constraint(equalToConstant:ceil(header.fittingSize.height)),
            body.topAnchor.constraint(equalTo:header.bottomAnchor, constant:16),
            body.leadingAnchor.constraint(equalTo:header.leadingAnchor),
            body.trailingAnchor.constraint(equalTo:header.trailingAnchor),
            body.bottomAnchor.constraint(equalTo:safe.bottomAnchor, constant:-Inset.page)
        ])
    }

    private func installScrollView() {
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
    }
    func display(_ views: [NSView]) {
        if scroll.superview == nil { installScrollView() }
        mainStack?.removeFromSuperview()
        let stack = UI.column(views, spacing: 16)
        document.addPinned(stack, inset: Inset.page)
        mainStack = stack
    }
    func render(force: Bool) { }
    func save(_ workspace: Workspace, success: String? = nil) {
        let model = model
        model.run {
            let applied = try await model.save(workspace)
            if let success {
                if applied { UI.done(success) } else { UI.message("已保存在本机，启动家庭服务后生效。") }
            }
        }
    }
    func refresh() { render(force: true) }
}
