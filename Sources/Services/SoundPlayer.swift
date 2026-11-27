import AVFoundation
import Foundation

@MainActor
final class SoundPlayer {
    static let shared = SoundPlayer()
    private var player: AVAudioPlayer?

    private init() {
        try? AVAudioSession.sharedInstance().setCategory(.ambient, mode: .default, options: [.mixWithOthers])
    }

    func play(_ name: String) {
        guard UserDefaults.standard.object(forKey: "enable_sounds") as? Bool ?? true else { return }
        guard let url = Bundle.main.url(forResource: name, withExtension: "caf") else { return }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.volume = 0.45
            p.prepareToPlay()
            p.play()
            player = p
        } catch {
            // Silent fallback if audio playback is unavailable
        }
    }
}
