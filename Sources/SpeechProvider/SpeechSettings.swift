import Foundation

/// The system owns Speak Selection and its shortcut. Keep this instruction
/// available even after a voice has been enabled in LowTalker.
public struct SpeechSettings: Sendable {
    public static let macURL = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent")!

    public let pane: String
    public let instructions: String

    public init(modernName: Bool, mobile: Bool) {
        pane = modernName ? "Read & Speak" : "Spoken Content"
        if mobile {
            instructions = "In Settings → Accessibility → \(pane), choose an enabled voice and turn on Speak Selection."
        } else {
            instructions = "In System Settings → Accessibility → \(pane), choose an enabled system voice and turn on Speak selection. The default shortcut is Option-Esc."
        }
    }
}
