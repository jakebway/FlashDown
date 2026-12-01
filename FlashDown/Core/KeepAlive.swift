import AVFoundation
import UIKit

/// Keeps downloads running when you leave the app: while something is downloading, a silent audio loop plays
/// (mixed with whatever else you listen to), which tells iOS the app is still busy so it isn't suspended.
final class KeepAlive {
    static let shared = KeepAlive()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?

    func start() {
        guard engine == nil else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            let frames: AVAudioFrameCount = 44100
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            if let channel = buffer.floatChannelData?[0] {
                memset(channel, 0, Int(frames) * MemoryLayout<Float>.size)
            }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
            player.play()
            self.engine = engine
            self.player = player
        } catch {
            engine = nil
            player = nil
        }
    }

    func stop() {
        guard engine != nil else { return }
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
