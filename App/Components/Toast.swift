import AppKit
import QuartzCore

/// Answers something the person just did, where they are working. One at a
/// time: a new toast replaces the old one. It leaves by itself, waits while
/// the pointer rests on it, and can carry a single follow-up such as Undo.
@MainActor final class ToastCenter {
    static let shared = ToastCenter()
    weak var host: NSView?
    private var current: ToastView?

    enum Kind { case done, info, warning }

    /// Returns false when no visible window can show it, so the caller can
    /// fall back to an alert or a notification.
    @discardableResult
    func show(_ text: String, kind: Kind = .done, action: (title: String, run: () -> Void)? = nil) -> Bool {
        guard let host, let window = host.window, window.isVisible, !window.isMiniaturized else { return false }
        current?.leave(replaced: true)
        let toast = ToastView(text: text, kind: kind, action: action)
        toast.onFinish = { [weak self, weak toast] in if self?.current === toast { self?.current = nil } }
        host.addSubview(toast)
        toast.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            toast.centerXAnchor.constraint(equalTo: host.safeAreaLayoutGuide.centerXAnchor),
            toast.topAnchor.constraint(equalTo: host.safeAreaLayoutGuide.topAnchor, constant: 12),
            toast.widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, multiplier: 0.8)
        ])
        host.layoutSubtreeIfNeeded()
        current = toast
        toast.enter()
        NSAccessibility.post(element: toast, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        return true
    }

    #if DEBUG
    /// Place a settled toast for offscreen renders.
    func place(_ text: String, kind: Kind = .done, action: String? = nil, in host: NSView) {
        let toast = ToastView(text: text, kind: kind, action: action.map { ($0, {}) })
        host.addSubview(toast)
        toast.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            toast.centerXAnchor.constraint(equalTo: host.safeAreaLayoutGuide.centerXAnchor),
            toast.topAnchor.constraint(equalTo: host.safeAreaLayoutGuide.topAnchor, constant: 12)
        ])
    }
    #endif
}

@MainActor final class ToastView: NSView {
    var onFinish: (() -> Void)?
    private let glass = NSGlassEffectView()
    private let panel = NSView()
    private var timer: Timer?
    private var remaining: TimeInterval
    private var started = Date()
    private var tracking: NSTrackingArea?
    private var leaving = false
    private let follow: (() -> Void)?

    init(text: String, kind: ToastCenter.Kind, action: (title: String, run: () -> Void)?) {
        follow = action?.run
        remaining = action == nil ? min(5, 2.6 + Double(text.count) * 0.06) : 6
        super.init(frame: .zero)
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.12
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -6)
        glass.style = .regular
        glass.cornerRadius = 20
        glass.contentView = panel
        addPinned(glass)
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 20
        panel.layer?.cornerCurve = .continuous
        panel.layer?.borderWidth = 0.6

        let symbol: String
        let tint: NSColor
        switch kind {
        case .done: symbol = "checkmark"; tint = .hpActive
        case .info: symbol = "info"; tint = .secondaryLabelColor
        case .warning: symbol = "exclamationmark"; tint = .systemOrange
        }
        let badge = IconTile(symbol, size: 24, tint: tint, prominent: kind != .info)
        badge.glyph.symbolConfiguration = .init(pointSize: 11, weight: .bold)
        let label = UI.text(text, 13, .medium)
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        var items: [NSView] = [badge, label]
        if let action {
            let button = ActionButton(action.title) { [weak self] in
                self?.follow?()
                self?.leave(replaced: false)
            }
            button.bezelStyle = .push
            button.isBordered = false
            button.contentTintColor = .controlAccentColor
            button.font = .systemFont(ofSize: 13, weight: .semibold)
            items.append(button)
        }
        let row = UI.row(items, spacing: 8)
        panel.addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: action == nil ? -16 : -10),
            row.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
            heightAnchor.constraint(equalToConstant: 40)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(text)
    }
    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let dark = isDarkAppearance
        panel.layer?.backgroundColor = resolved(dark ? NSColor(white: 0.16, alpha: 0.62) : NSColor(white: 1, alpha: 0.7))
        panel.layer?.borderColor = resolved(NSColor.white.withAlphaComponent(dark ? 0.14 : 0.9))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { pause() }
    override func mouseExited(with event: NSEvent) { resume() }

    func enter() {
        resume()
        guard allowsInteractionMotion, let layer else { return }
        let fade = Motion.basic("opacity", from: 0, to: 1, duration: 0.32, curve: Motion.Curve.out)
        layer.add(fade, forKey: "enter.opacity")
        guard !Motion.reduced else { return }
        let drop = Motion.basic("transform", from: centered(scale: 0.96, dy: 10), to: CATransform3DIdentity,
                                duration: 0.5, curve: Motion.Curve.toast)
        layer.add(drop, forKey: "enter.transform")
        sheen()
    }

    /// A light band crosses once when the toast confirms something finished.
    private func sheen() {
        guard let base = panel.layer, follow == nil else { return }
        let band = CAGradientLayer()
        band.colors = [NSColor.white.withAlphaComponent(0).cgColor, NSColor.white.withAlphaComponent(isDarkAppearance ? 0.12 : 0.55).cgColor,
                       NSColor.white.withAlphaComponent(0).cgColor]
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.frame = CGRect(x: -80, y: 0, width: 80, height: 40)
        base.addSublayer(band)
        let travel = Motion.basic("position.x", from: -40, to: bounds.width + 40, duration: 0.9, curve: Motion.Curve.out)
        travel.beginTime = CACurrentMediaTime() + 0.18
        travel.fillMode = .backwards
        CATransaction.begin()
        CATransaction.setCompletionBlock { band.removeFromSuperlayer() }
        band.add(travel, forKey: "sheen")
        CATransaction.commit()
        band.position.x = bounds.width + 40
    }

    private func pause() {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        remaining = max(1.2, remaining - Date().timeIntervalSince(started))
    }
    private func resume() {
        guard timer == nil, !leaving else { return }
        started = Date()
        timer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.leave(replaced: false) }
        }
    }

    func leave(replaced: Bool) {
        guard !leaving else { return }
        leaving = true
        timer?.invalidate()
        timer = nil
        guard allowsInteractionMotion, let layer else {
            removeFromSuperview(); onFinish?(); return
        }
        let duration = replaced ? 0.14 : 0.22
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated { self?.removeFromSuperview(); self?.onFinish?() }
        }
        let fade = Motion.basic("opacity", from: 1, to: 0, duration: duration, curve: Motion.Curve.in)
        fade.fillMode = .forwards; fade.isRemovedOnCompletion = false
        layer.add(fade, forKey: "leave.opacity")
        if !Motion.reduced {
            let lift = Motion.basic("transform", from: CATransform3DIdentity, to: centered(scale: 0.98, dy: 6),
                                    duration: duration, curve: Motion.Curve.in)
            lift.fillMode = .forwards; lift.isRemovedOnCompletion = false
            layer.add(lift, forKey: "leave.transform")
        }
        CATransaction.commit()
    }
}
