import AppKit
import QuartzCore

enum InteractionTiming {
    static let page = 0.26
}

/// Animate explicit actions only. Status updates and live counters stay still.
@MainActor extension NSView {
    var allowsInteractionMotion: Bool {
        guard let window, window.isVisible, window.isKeyWindow, !window.isMiniaturized,
              window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor,
              NSApp.isActive, !NSApp.isHidden else { return false }
        return !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    func revealContent(x: CGFloat = 0, y: CGFloat = 0, page: Bool = false) {
        guard allowsInteractionMotion else { return }
        wantsLayer = true
        guard let layer else { return }
        let transition = CAAnimationGroup()
        transition.duration = page ? InteractionTiming.page : 0.18
        transition.timingFunction = CAMediaTimingFunction(controlPoints: 0.19, 0.76, 0.23, 1)
        let appearance = CABasicAnimation(keyPath: "opacity")
        appearance.fromValue = page ? 0.5 : 0.62
        appearance.toValue = 1
        let movement = CABasicAnimation(keyPath: "transform")
        let scale = page ? 0.985 : 0.994
        // Layer-backed AppKit views can use a bottom-left anchor.
        let origin = layer.anchorPoint
        let dx = x + (0.5 - origin.x) * bounds.width * (1 - scale)
        let dy = y + (0.5 - origin.y) * bounds.height * (1 - scale)
        movement.fromValue = CATransform3DScale(CATransform3DMakeTranslation(dx,dy,0), scale,scale,1)
        movement.toValue = CATransform3DIdentity
        transition.animations = [appearance,movement]
        layer.add(transition,forKey:"HomoProxy.reveal")
    }
}
