import AVFoundation
import UIKit

@MainActor
final class KeyboardScreenAwake {
    private var looper: AVPlayerLooper?
    private var layer: AVPlayerLayer?

    func hold(in view: UIView) {
        if layer == nil { layer = makeLayer() }
        guard let layer, layer.superlayer !== view.layer else { return }
        view.layer.addSublayer(layer)
        layer.player?.play()
    }

    func release() {
        layer?.player?.pause()
        looper?.disableLooping()
        layer?.removeFromSuperlayer()
        looper = nil
        layer = nil
    }

    private func makeLayer() -> AVPlayerLayer? {
        guard let video = Bundle.main.url(forResource: "KeyboardAwake", withExtension: "mp4") else { return nil }
        let player = AVQueuePlayer()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = true
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: video))
        let layer = AVPlayerLayer(player: player)
        layer.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        layer.opacity = 0.02
        return layer
    }
}
