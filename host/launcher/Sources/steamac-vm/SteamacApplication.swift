import AppKit
import Foundation

/// Routes key events to the guest before AppKit's key-equivalent/menu machinery (which would
/// otherwise swallow Cmd-combos and their keyUps).
final class SteamacApplication: NSApplication {
    weak var router: WindowController?

    override func sendEvent(_ event: NSEvent) {
        if let router, router.handleKeyEvent(event) { return }
        super.sendEvent(event)
    }
}
