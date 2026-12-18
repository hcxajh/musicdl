import AppKit
import MediaPlayer

/// Media keys, Control Center and the Touch Bar show and control what plays.
@MainActor
final class NowPlayingManager {
    var onToggle: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onSeek: ((Double) -> Void)?
    private var tokens: [Any] = []

    private func handler(_ action: @escaping () -> Void) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { _ in
            Task { @MainActor in action() }
            return .success
        }
    }

    func install() {
        let center = MPRemoteCommandCenter.shared()
        tokens = [
            center.playCommand.addTarget(handler: handler { [weak self] in self?.onToggle?() }),
            center.pauseCommand.addTarget(handler: handler { [weak self] in self?.onToggle?() }),
            center.togglePlayPauseCommand.addTarget(handler: handler { [weak self] in self?.onToggle?() }),
            center.nextTrackCommand.addTarget(handler: handler { [weak self] in self?.onNext?() }),
            center.previousTrackCommand.addTarget(handler: handler { [weak self] in self?.onPrevious?() }),
            center.changePlaybackPositionCommand.addTarget { [weak self] event in
                let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
                Task { @MainActor in if let position { self?.onSeek?(position) } }
                return .success
            }
        ]
    }

    func update(track: Track?, position: Double, duration: Double, playing: Bool, artwork: NSImage?) {
        var info: [String: Any] = [:]
        if let track {
            info[MPMediaItemPropertyTitle] = track.songName
            info[MPMediaItemPropertyArtist] = track.singers
            info[MPMediaItemPropertyAlbumTitle] = track.album
        }
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: NSSize(width: 600, height: 600)) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func clear() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}
