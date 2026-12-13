import Foundation

/// Display geometry shared by the option parser, the settings model and the window.
/// Plain values only: `Options` reads these without pulling in AppKit or the libkrun wrapper.
enum Geometry {
    /// libkrun's virtio-gpu display limit per side.
    static let maxDisplaySide = 8192
    /// Smallest usable guest window (points).
    static let minGuestWidth = 800
    static let minGuestHeight = 500

    /// Guest display size for a content size in points at `scale` guest pixels per point: rounded
    /// down to even, at least the minimum, at most `maxDisplaySide` per side (a scale above 1 is
    /// lowered, keeping the aspect, until the longer side fits).
    static func guestSize(width: Double, height: Double, scale: Double) -> (Int, Int) {
        let maxSide = maxDisplaySide & ~1
        let pw = max(Double(minGuestWidth), width), ph = max(Double(minGuestHeight), height)
        let s = max(1, min(scale, Double(maxSide) / max(pw, ph)))
        return (min(maxSide, Int(pw * s) & ~1), min(maxSide, Int(ph * s) & ~1))
    }
}

/// The screen the VM window opens on, as plain values: the option parser picks the boot window
/// size from it without depending on AppKit. `ScreenMetrics.current()` (Window.swift) reads it.
struct ScreenMetrics {
    var visibleWidth: Double
    var visibleHeight: Double
    var backingScaleFactor: Double = 1
    /// Height of the window title bar above the content.
    var titleBarHeight: Double = 0

    /// Used by self-tests and any caller without a screen.
    static let fallback = ScreenMetrics(visibleWidth: 1280, visibleHeight: 800)

    /// Largest content size (even, >= the minimum) that fits below the title bar.
    func fitContentSize() -> (Int, Int) {
        let maxSide = Geometry.maxDisplaySide & ~1
        let w = min(maxSide, max(Geometry.minGuestWidth, Int(visibleWidth) & ~1))
        let h = min(maxSide, max(Geometry.minGuestHeight, Int(visibleHeight - titleBarHeight) & ~1))
        return (w, h)
    }
}
