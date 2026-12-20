import AppKit
import QuartzCore

enum InteractionTiming {
    static let page = 0.34
}

/// One curve per role. Entrances ease out, exits ease in, on-screen moves
/// ease in and out, small confirmations may overshoot, and anything a person
/// lets go of settles on a spring. Durations shrink on the way out.
enum Motion {
    enum Curve {
        static let out = CAMediaTimingFunction(controlPoints: 0, 0, 0.58, 1)
        static let outStrong = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        static let `in` = CAMediaTimingFunction(controlPoints: 0.42, 0, 1, 1)
        static let inOut = CAMediaTimingFunction(controlPoints: 0.42, 0, 0.58, 1)
        static let overshoot = CAMediaTimingFunction(controlPoints: 0.34, 1.56, 0.64, 1)
        static let toast = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
        static let glide = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)
    }
    enum Duration {
        static let hover = 0.12
        static let press = 0.1
        static let small = 0.2
        static let exit = 0.16
        static let medium = 0.3
        static let large = 0.42
    }

    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// A critically damped settle with a hint of life, sized by the time it
    /// takes to look finished rather than by physical constants.
    static func spring(_ keyPath: String, from: Any?, to: Any?, duration: Double = 0.38, bounce: Double = 0.12) -> CABasicAnimation {
        let spring = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
        spring.keyPath = keyPath
        spring.fromValue = from
        spring.toValue = to
        spring.duration = spring.settlingDuration
        return spring
    }

    static func basic(_ keyPath: String, from: Any?, to: Any?, duration: Double, curve: CAMediaTimingFunction) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = curve
        return animation
    }
}

/// Animate explicit actions only. Status updates and live counters stay still.
@MainActor extension NSView {
    var allowsInteractionMotion: Bool {
        guard let window, window.isVisible, window.isKeyWindow || window.isMainWindow || window.sheetParent != nil,
              !window.isMiniaturized, window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor,
              NSApp.isActive, !NSApp.isHidden else { return false }
        return !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// Layer-backed AppKit views anchor at their bottom-left corner. Return a
    /// transform that scales around the visual center and then translates.
    func centered(scale: CGFloat, dx: CGFloat = 0, dy: CGFloat = 0) -> CATransform3D {
        let origin = layer?.anchorPoint ?? .zero
        let x = dx + (0.5 - origin.x) * bounds.width * (1 - scale)
        let y = dy + (0.5 - origin.y) * bounds.height * (1 - scale)
        return CATransform3DScale(CATransform3DMakeTranslation(x, y, 0), scale, scale, 1)
    }

    /// Entrance for content that replaces other content in place. Opacity
    /// leads; position and scale follow on the strong ease-out.
    func revealContent(x: CGFloat = 0, y: CGFloat = 0, page: Bool = false, delay: Double = 0) {
        guard allowsInteractionMotion else { return }
        wantsLayer = true
        guard let layer else { return }
        let begin = CACurrentMediaTime() + delay
        let duration = page ? InteractionTiming.page : 0.22
        let appearance = Motion.basic("opacity", from: page ? 0.0 : 0.55, to: 1, duration: duration * 0.7, curve: Motion.Curve.out)
        appearance.beginTime = begin
        appearance.fillMode = .backwards
        layer.add(appearance, forKey: "HomoProxy.reveal.opacity")
        guard !Motion.reduced else { return }
        let movement = Motion.basic("transform", from: centered(scale: page ? 0.985 : 0.994, dx: x, dy: y),
                                    to: CATransform3DIdentity, duration: duration, curve: Motion.Curve.outStrong)
        movement.beginTime = begin
        movement.fillMode = .backwards
        layer.add(movement, forKey: "HomoProxy.reveal.transform")
    }

    /// Land a group in steps: each part follows the previous by a beat.
    func revealSequence(_ parts: [NSView], y: CGFloat = 8, step: Double = 0.035) {
        guard allowsInteractionMotion else { return }
        for (index, part) in parts.enumerated() {
            part.revealContent(y: y, page: true, delay: Double(index) * step)
        }
    }

    /// A small confirmation that lands with a little overshoot. Use on icons,
    /// checkmarks and badges, never on anything larger than about 64 points.
    func pop(from scale: CGFloat = 0.55, delay: Double = 0) {
        guard allowsInteractionMotion else { return }
        wantsLayer = true
        guard let layer else { return }
        let begin = CACurrentMediaTime() + delay
        let fade = Motion.basic("opacity", from: 0, to: 1, duration: 0.14, curve: Motion.Curve.out)
        fade.beginTime = begin; fade.fillMode = .backwards
        layer.add(fade, forKey: "HomoProxy.pop.opacity")
        guard !Motion.reduced else { return }
        let grow = Motion.basic("transform", from: centered(scale: scale), to: CATransform3DIdentity,
                                duration: 0.32, curve: Motion.Curve.overshoot)
        grow.beginTime = begin; grow.fillMode = .backwards
        layer.add(grow, forKey: "HomoProxy.pop.transform")
    }

    /// The macOS way to say "not accepted": a short horizontal shake.
    func shake() {
        guard window?.isVisible == true, !Motion.reduced else { NSSound.beep(); return }
        wantsLayer = true
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [0, -7, 6, -4, 3, -1, 0]
        shake.keyTimes = [0, 0.15, 0.32, 0.5, 0.68, 0.84, 1]
        shake.duration = 0.42
        shake.timingFunction = Motion.Curve.out
        layer?.add(shake, forKey: "HomoProxy.shake")
    }

    /// Hold a pressed scale while the pointer is down; spring back on release
    /// from wherever the press animation currently is.
    func press(_ down: Bool, scale: CGFloat = 0.97) {
        wantsLayer = true
        guard let layer else { return }
        let target = down ? centered(scale: scale) : CATransform3DIdentity
        guard allowsInteractionMotion, !Motion.reduced else {
            layer.removeAnimation(forKey: "HomoProxy.press")
            return
        }
        let current = layer.presentation()?.transform ?? layer.transform
        let animation: CABasicAnimation = down
            ? Motion.basic("transform", from: current, to: target, duration: Motion.Duration.press, curve: Motion.Curve.out)
            : Motion.spring("transform", from: current, to: target, duration: 0.32, bounce: 0.28)
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = !down
        layer.add(animation, forKey: "HomoProxy.press")
    }

    /// Cross-fade the next content change of this view, for text or symbols
    /// that change because the person did something.
    func crossfadeNextChange(duration: Double = Motion.Duration.small) {
        guard allowsInteractionMotion else { return }
        wantsLayer = true
        let fade = CATransition()
        fade.type = .fade
        fade.duration = duration
        fade.timingFunction = Motion.Curve.out
        layer?.add(fade, forKey: "HomoProxy.crossfade")
    }

    /// Fade a color property on this view's layer from its current value.
    func animateLayerColor(_ keyPath: String, to color: CGColor?, duration: Double = Motion.Duration.hover) {
        wantsLayer = true
        guard let layer else { return }
        if allowsInteractionMotion {
            let from = layer.presentation()?.value(forKeyPath: keyPath) ?? layer.value(forKeyPath: keyPath)
            layer.add(Motion.basic(keyPath, from: from, to: color, duration: duration, curve: Motion.Curve.out), forKey: "HomoProxy.\(keyPath)")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(color, forKeyPath: keyPath)
        CATransaction.commit()
    }
}
