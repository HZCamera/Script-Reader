import SwiftUI

// Sides Prompter: the script view, marks and cues are the same web app as
// hzcamera.github.io/Script-Reader, bundled inside the app so it works offline.
// Speech recognition, the mic level and haptics are native (see SpeechEngine.swift).
@main
struct SidesPrompterApp: App {
    var body: some Scene {
        WindowGroup {
            PrompterWebView()
                .ignoresSafeArea()
        }
    }
}
