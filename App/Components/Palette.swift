import AppKit

extension NSColor {
    private static func adaptive(_ light: Int, _ dark: Int) -> NSColor {
        NSColor(name:nil) { appearance in
            let rgb = appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed:CGFloat((rgb >> 16) & 255)/255,
                           green:CGFloat((rgb >> 8) & 255)/255,blue:CGFloat(rgb & 255)/255,alpha:1)
        }
    }
    static var hpMist: NSColor { adaptive(0x506F8B,0x92B3D2) }
    static var hpActive: NSColor { adaptive(0x574B3C,0xDBC5AE) }
    static var hpAccent: NSColor { adaptive(0xAC451A,0xFFAC69) }
    static var hpPlum: NSColor { adaptive(0x995079,0xE09ABB) }
    static var hpAmber: NSColor { adaptive(0xBD5E0B,0xFFB34F) }
}

extension Page {
    fileprivate var hue: CGFloat {
        switch self {
        case .overview: 209
        case .devices: 280
        case .connections: 348
        case .gateway: 43
        case .profile: 17
        case .rules: 29
        case .logs: 317
        }
    }

    var accent:NSColor {
        if self == .overview { return NSColor.hpMist }
        let h = hue / 360.0
        return NSColor(name:nil) { look in
            let dark = look.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
            let reduced = h > 0.10 && h < 0.6
            return NSColor(hue:h,saturation:dark ? 0.40 : 0.63,
                           brightness:dark ? 0.97 : (reduced ? 0.43 : 0.59),alpha:1)
        }
    }
}

/// Sidebar and detail pane derive the same fixed colors independently.
struct PageTint {
    let top, middle, bottom, corner: NSColor
}

extension PageTint {
    init(_ page: Page, dark: Bool) {
        let overview = page == .overview
        func color(_ offset: CGFloat, _ saturation: CGFloat, _ brightness: CGFloat) -> NSColor {
            NSColor(hue: (page.hue + offset) / 360, saturation: saturation, brightness: brightness, alpha: 1)
                .usingColorSpace(.sRGB) ?? .windowBackgroundColor
        }
        if dark {
            top = color(-6, 0.41, 0.195)
            middle = color(6, 0.34, 0.174)
            bottom = color(1, 0.22, 0.145)
            corner = color(-4, 0.39, 0.207)
        } else {
            top = color(-6, 0.166, overview ? 0.868 : 0.937)
            middle = color(6, 0.126, overview ? 0.91 : 0.944)
            bottom = color(1, 0.064, overview ? 0.878 : 0.925)
            corner = color(-4, 0.134, overview ? 0.855 : 0.91)
        }
    }
}

/// Concentric radii: a box inset by p inside a container of radius R gets
/// R - p, so both corners share one center. Pills and circles stay round.
enum Radius {
    static let card: CGFloat = 20
    /// Rows inside a list card padded by `Inset.list`.
    static let row: CGFloat = card - Inset.list
    /// Tiles inside a grid card padded by `Inset.grid`.
    static let tile: CGFloat = card - Inset.grid
    static let control: CGFloat = 8
    static let icon: CGFloat = 9
}

enum Inset {
    static let card: CGFloat = 16
    static let list: CGFloat = 8
    static let grid: CGFloat = 10
    static let page: CGFloat = 24
}

extension NSColor {
    /// A wash of the given color that stays readable on glass in both looks.
    func wash(_ light: CGFloat, dark: CGFloat? = nil) -> NSColor {
        NSColor(name: nil) { look in
            let isDark = look.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            var resolved = self
            look.performAsCurrentDrawingAppearance { resolved = self.usingColorSpace(.sRGB) ?? self }
            return resolved.withAlphaComponent(isDark ? (dark ?? light * 1.45) : light)
        }
    }
    static var hpHover: NSColor { NSColor.labelColor.wash(0.045, dark: 0.07) }
    static var hpPressed: NSColor { NSColor.labelColor.wash(0.08, dark: 0.11) }
    static var hpHairline: NSColor { NSColor.labelColor.wash(0.08, dark: 0.1) }
}
