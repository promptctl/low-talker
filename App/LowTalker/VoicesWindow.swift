import AppKit
import PocketSpeech
import SwiftUI

@MainActor final class VoicesWindow {
    private let window: NSWindow

    init() {
        let view = VoicesView { try PocketSpeech.inContainingApp(.main) }
        window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Voices"
        window.setContentSize(NSSize(width: 560, height: 480))
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
    }

    func show() {
        let config = NSWorkspace.OpenConfiguration()
        config.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
        window.makeKeyAndOrderFront(nil)
    }
}
