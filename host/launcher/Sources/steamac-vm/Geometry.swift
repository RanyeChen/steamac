import Foundation

/// Display geometry shared by the option parser, the settings model and the window.
/// Plain values only: `Options` reads these without pulling in AppKit or the libkrun wrapper.
enum Geometry {
    /// libkrun's virtio-gpu display limit per side.
    static let maxDisplaySide = 8192
    /// Smallest usable guest window (points).
    static let minGuestWidth = 800
    static let minGuestHeight = 500
}
