import AVFAudio
import SwiftUI

@main
struct Stereo3DApp: App {
    @AppStorage("appLanguage") private var appLanguageRawValue = AppLanguage.system.rawValue
    @AppStorage("appTheme") private var appThemeRawValue = AppTheme.system.rawValue

    init() {
        configureAudioSessionForPlayback()
    }

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(\.locale, selectedLocale)
                .preferredColorScheme(selectedTheme.colorScheme)
        }
    }

    private var selectedLocale: Locale {
        let selected = AppLanguage(rawValue: appLanguageRawValue) ?? .system
        return selected.locale
    }

    private var selectedTheme: AppTheme {
        AppTheme(rawValue: appThemeRawValue) ?? .system
    }

    private func configureAudioSessionForPlayback() {
#if os(iOS) && !targetEnvironment(macCatalyst)
        let session = AVAudioSession.sharedInstance()
        do {
            // AVPlayer activates the session when playback starts.
            try session.setCategory(.playback, mode: .moviePlayback)
        } catch {
#if DEBUG
            print("Failed to configure AVAudioSession for playback: \(error)")
#endif
        }
#endif
    }
}
