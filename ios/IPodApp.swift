import SwiftUI
import AVFoundation

@main
struct IPodApp: App {
    /// The published GitHub Pages site. Only this origin may send haptic messages.
    static let hostedURL = URL(string: "https://yartproductions.github.io/ipod/")!

    init() {
        // Playback category so local music keeps playing with the silent switch on, and
        // (together with UIBackgroundModes = audio) can continue when the screen locks.
        // Background playback inside WKWebView still has to be confirmed on a physical iPhone.
        IPodCrashLog.shared.install()
        _ = IPodClap.shared   // crash reports go to Documents/Crash Reports (visible in Finder)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        IPodAlarm.shared.install()   // wake-up alarm notifications start the music
        IPodLocShare.shared.resume()   // friends location: picks up again when iOS relaunches the app for a move
        IPodExpiry.schedule()        // warn before the free-account signing runs out
    }

    var body: some Scene {
        WindowGroup {
            IPodWebView(hostedURL: Self.hostedURL)
                .ignoresSafeArea()   // the container pins the web view edge to edge; the page handles safe areas
            .background(Color.black)
            .preferredColorScheme(.dark)
            .statusBarHidden(true)
        }
    }
}
