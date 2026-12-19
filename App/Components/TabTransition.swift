import AppKit

/// A trajectory belongs to a single navigation, not to a page or a display
/// frame. Retaining the last shape per destination prevents a round trip
/// from drawing the same arc twice.
struct TabTransition {
    static let duration = 0.52

    struct Routes {
        private var lastOrigin: CGFloat?
        private var lastVisit: [Page: Arc] = [:]

        mutating func next(for page: Page) -> Arc {
            let previous = lastVisit[page]
            let origin = sample(0.05...0.95, awayFrom: lastOrigin, gap: 0.17)
            let arc = Arc(origin: origin,
                          bend: sample(0.02...0.98, awayFrom: previous?.bend, gap: 0.39),
                          end: origin < 0.5 ? .random(in: 0.61...0.96) : .random(in: 0.04...0.39),
                          reach: sample(0.095...0.34, awayFrom: previous?.reach, gap: 0.102),
                          skew: .random(in: -0.44...0.44))
            lastVisit[page] = arc
            lastOrigin = origin
            return arc
        }

        // Draw uniformly from the two remaining intervals without a retry loop.
        private func sample(_ range: ClosedRange<CGFloat>, awayFrom last: CGFloat?, gap: CGFloat) -> CGFloat {
            guard let last else { return .random(in: range) }
            let left = max(0, last - gap - range.lowerBound)
            let right = max(0, range.upperBound - last - gap)
            let n = CGFloat.random(in: 0..<(left + right))
            return n < left ? range.lowerBound + n : range.upperBound - (n - left)
        }
    }

    struct Arc {
        let origin, bend, end, reach, skew: CGFloat

        func center(_ t: CGFloat) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: reach * sin(t * .pi) * (1 + skew * (2 * t - 1)),
                           y: u*u * origin + 2*u*t * bend + t*t * end)
        }
    }

    struct Frame {
        let tint: PageTint
        var center = CGPoint.zero
        var strength: CGFloat = 0
    }

    let arc: Arc
    let start: Frame
    let destination: PageTint

    func frame(at fraction: Double) -> Frame {
        guard fraction > 0 else { return start }
        guard fraction < 1 else { return Frame(tint: destination) }
        let t = CGFloat(fraction)
        let point = arc.center(t)
        let arrival = pow(sin(.pi * t), 2)
        let outgoing = start.strength * pow(1 - t, 4)
        let weight = min(1, arrival + outgoing)
        let mix = arrival / max(0.000001, arrival + outgoing)
        let center = CGPoint(x: start.center.x + mix * (point.x - start.center.x),
                             y: start.center.y + mix * (point.y - start.center.y))
        func blend(_ a: NSColor, _ b: NSColor, at height: CGFloat) -> NSColor {
            let delay = abs(arc.origin - height) * 0.36
            let p = min(1, max(0, (t - delay) / 0.64))
            return a.blended(withFraction: p * p * (3 - 2 * p), of: b) ?? b
        }
        let source = start.tint
        let tint = PageTint(top: blend(source.top, destination.top, at: 0),
                            middle: blend(source.middle, destination.middle, at: 0.42),
                            bottom: blend(source.bottom, destination.bottom, at: 0.96),
                            corner: blend(source.corner, destination.corner, at: 0.85))
        return Frame(tint: tint, center: center, strength: weight)
    }
}
