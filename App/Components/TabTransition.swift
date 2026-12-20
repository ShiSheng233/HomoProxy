import AppKit

/// One color field spans the sidebar and the page, measured in a shared
/// space: x in page widths from the sidebar divider (negative under the
/// sidebar), y in window heights from the top. Both panes draw the same
/// field, so a color band always sits at the same height on either side.
///
/// A tab change sends a drop of the destination color from the row that was
/// selected to the row that is chosen, travelling with the selection pill,
/// then lets it bloom into the page while the whole field settles on the
/// new tint. The drop is the destination color, so it dissolves into the
/// field instead of flashing.
struct TabTransition {
    static let duration = 0.9
    /// Fraction of the timeline spent travelling between the two rows. The
    /// sidebar pill lands at about the same moment.
    static let glide = 0.48

    struct Routes {
        private var lastVisit: [Page: Arc] = [:]

        /// The two ends are fixed by the rows; the path between them varies
        /// on every switch so a round trip never draws the same curve twice.
        mutating func next(for page: Page, from origin: CGPoint, to end: CGPoint) -> Arc {
            let previous = lastVisit[page]
            let middle = (origin.y + end.y) / 2
            let arc = Arc(origin: origin, end: end,
                          bend: middle + sample(-0.22...0.22, awayFrom: previous.map { $0.bend - (($0.origin.y + $0.end.y) / 2) }, gap: 0.12),
                          reach: sample(0.05...0.2, awayFrom: previous?.reach, gap: 0.05),
                          skew: .random(in: -0.4...0.4),
                          drift: sample(0.1...0.24, awayFrom: previous?.drift, gap: 0.04))
            lastVisit[page] = arc
            return arc
        }

        // Draw uniformly from the two remaining intervals without a retry loop.
        private func sample(_ range: ClosedRange<CGFloat>, awayFrom last: CGFloat?, gap: CGFloat) -> CGFloat {
            guard let last else { return .random(in: range) }
            let left = max(0, last - gap - range.lowerBound)
            let right = max(0, range.upperBound - last - gap)
            guard left + right > 0 else { return .random(in: range) }
            let n = CGFloat.random(in: 0..<(left + right))
            return n < left ? range.lowerBound + n : range.upperBound - (n - left)
        }
    }

    struct Arc {
        let origin, end: CGPoint
        let bend, reach, skew, drift: CGFloat

        /// The travelling part, for s in 0...1.
        func center(_ s: CGFloat) -> CGPoint {
            let u = 1 - s
            let bulge = reach * sin(s * .pi) * (1 + skew * (2 * s - 1))
            return CGPoint(x: origin.x + (end.x - origin.x) * s + bulge,
                           y: u*u * origin.y + 2*u*s * bend + s*s * end.y)
        }
    }

    struct Drop {
        var center: CGPoint
        var radius: CGFloat
        var strength: CGFloat
        var color: NSColor
    }

    struct Frame {
        let tint: PageTint
        var drop: Drop?
        /// The previous drop when a switch interrupts another one.
        var trailing: Drop?
    }

    let arc: Arc
    let start: Frame
    let destination: PageTint

    static func smoother(_ x: CGFloat) -> CGFloat {
        let t = min(1, max(0, x))
        return t * t * t * (t * (6 * t - 15) + 10)
    }

    func frame(at fraction: Double) -> Frame {
        guard fraction > 0 else { return start }
        guard fraction < 1 else { return Frame(tint: destination) }
        let t = CGFloat(fraction)
        let glide = CGFloat(Self.glide)

        // Travel on a smooth in-out, then drift a little into the page.
        let travel = Self.smoother(t / glide)
        let bloom = t <= glide ? 0 : 1 - pow(1 - (t - glide) / (1 - glide), 3)
        var center = arc.center(travel)
        center.x += arc.drift * bloom
        // Fade in quickly, hold, then dissolve as the field catches up.
        let rise = Self.smoother(t / 0.22)
        let fall = 1 - Self.smoother((t - glide * 0.8) / (1 - glide * 0.8))
        let drop = Drop(center: center, radius: 1 + 0.9 * bloom, strength: 0.62 * rise * fall,
                        color: destination.top)

        // An interrupted drop stays where it was and fades out.
        var trailing = start.drop
        trailing?.strength *= pow(1 - min(1, t / 0.35), 2)

        // Each band turns once the drop is near its height, so the color
        // seems to spread from the chosen row rather than switch all at once.
        func blend(_ a: NSColor, _ b: NSColor, at height: CGFloat) -> NSColor {
            let delay = 0.14 + abs(arc.end.y - height) * 0.32
            let p = Self.smoother((t - delay) / 0.52)
            return a.blended(withFraction: p, of: b) ?? b
        }
        let source = start.tint
        let tint = PageTint(top: blend(source.top, destination.top, at: 0),
                            middle: blend(source.middle, destination.middle, at: 0.42),
                            bottom: blend(source.bottom, destination.bottom, at: 0.96),
                            corner: blend(source.corner, destination.corner, at: 0.85))
        return Frame(tint: tint, drop: drop, trailing: trailing)
    }
}
