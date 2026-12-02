#if CARPLAY
import CarPlay

/// Uses the same player, setting and feedback transport as the phone.
@MainActor
final class CarPlayMixControls {
    enum Action: Equatable { case mix, up, down, undo }

    private let player: MusicPlayer
    private let enabled: () -> Bool
    private let canConnect: () -> Bool
    private let canStream: (MusicItem) -> Bool
    private let loading: () -> Bool
    private let startMix: (MusicItem) -> Void
    private let showError: (String) -> Void

    init(player: MusicPlayer, enabled: @escaping () -> Bool,
         canConnect: @escaping () -> Bool, canStream: @escaping (MusicItem) -> Bool = { _ in true },
         loading: @escaping () -> Bool,
         startMix: @escaping (MusicItem) -> Void, showError: @escaping (String) -> Void) {
        self.player = player
        self.enabled = enabled
        self.canConnect = canConnect
        self.canStream = canStream
        self.loading = loading
        self.startMix = startMix
        self.showError = showError
    }

    var canStartMix: Bool { enabled() && canConnect() && !loading() && !player.mixFeedbackSaving }

    private var canRateCurrent: Bool {
        guard let context = player.mixContext, let track = player.current else { return false }
        return track.id != context.seedID && track.id != context.account + ":" + context.seedID
    }

    func buttons() -> [CPNowPlayingButton] {
        guard enabled(), let track = player.current else { return [] }
        let available = canStartMix && canStream(track)
        var buttons: [CPNowPlayingButton] = [button(.mix, symbol: "sparkles", label: "Start AudioMuse mix", available: available)]
        if canRateCurrent {
            buttons.append(button(.down, symbol: "hand.thumbsdown", label: "Poor fit for this mix",
                                  selected: player.mixVote(for: track) == .down, available: available))
            buttons.append(button(.up, symbol: "hand.thumbsup", label: "Good fit for this mix",
                                  selected: player.mixVote(for: track) == .up, available: available))
        }
        if player.mixContext != nil && player.lastMixRatedTrack != nil {
            buttons.append(button(.undo, symbol: "arrow.uturn.backward", label: "Undo last mix rating", available: available))
        }
        return buttons
    }

    private func button(_ action: Action, symbol: String, label: String, selected: Bool = false, available: Bool) -> CPNowPlayingButton {
        let image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 24))!
        let button = CPNowPlayingImageButton(image: image) { [weak self] _ in
            Task { @MainActor in await self?.perform(action) }
        }
        button.accessibilityLabel = label
        button.isSelected = selected
        button.isEnabled = available
        return button
    }

    /// Recheck live state at tap time: the displayed button may belong to the previous song.
    @discardableResult
    func perform(_ action: Action) async -> Bool {
        guard canStartMix, let current = player.current, canStream(current) else { return false }
        if case .mix = action {
            guard let track = player.current else { return false }
            startMix(track)
            return true
        }
        let context = player.mixContext
        let revision = player.queueRevision
        guard context != nil else { return false }
        let success: Bool
        switch action {
        case .mix: return false
        case .undo:
            success = await player.undoMixRating()
        case .up, .down:
            guard canRateCurrent, let track = player.current else { return false }
            let vote: MixVote = action == .up ? .up : .down
            success = await player.rateMixTrack(track, vote: player.mixVote(for: track) == vote ? nil : vote)
        }
        if !success, player.queueRevision == revision, player.mixContext == context, enabled(), let error = player.error {
            showError(error)
        }
        return success
    }
}
#endif
