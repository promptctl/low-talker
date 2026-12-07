import PocketSpeech
import SwiftUI

@main struct LowTalkerMobile: App {
    var body: some Scene {
        WindowGroup { VoicesView { try PocketSpeech.inContainingApp(.main) } }
    }
}
