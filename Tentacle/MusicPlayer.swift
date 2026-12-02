import AVFoundation
import MediaPlayer
import Combine

@MainActor
final class MusicPlayer: ObservableObject {
    @Published private(set) var queue: [MusicItem] = []
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var error: String?
    var client: JellyfinClient?
    weak var downloads: DownloadStore?
    weak var connection: ConnectionStatus?
    var sourceURL: URL? { (engine.currentItem?.asset as? AVURLAsset)?.url }
    var current: MusicItem? { queue.indices.contains(index) ? queue[index] : nil }
    @Published private(set) var mixContext: MixContext?
    @Published private(set) var mixFeedback: [String: Int] = [:]
    @Published private(set) var mixFeedbackSaving = false
    @Published private(set) var lastMixRatedTrack: MusicItem?
    private var previousMixVote: MixVote?
    private(set) var queueRevision = UUID()
    private let engine = AVPlayer()
    private let normalizationDefaults: UserDefaults
    @Published var childFriendly: Bool {
        didSet {
            normalizationDefaults.set(childFriendly, forKey: "child-friendly-listening")
            if childFriendly, let current, !ChildFriendlyPolicy.allows(current, enabled: true) {
                loadCurrent()
            }
        }
    }
    @Published var normalizationMode: VolumeNormalization {
        didSet {
            normalizationDefaults.set(normalizationMode.rawValue, forKey: "volume-normalization")
            configureNormalization()
        }
    }
    @Published private(set) var normalizationMessage: String?
    @Published private(set) var normalizationActive = false
    private var normalizationRevision = UUID()
    private var normalizationTask: Task<Void, Never>?
    private var normalizationTap: NormalizationTap?
    private var normalizationPreparing = false
    private var wantsPlayback = false

    private var timer: Any?
    private var endObserver: NSObjectProtocol?
    private var itemObservation: NSKeyValueObservation?
    private var timeObservation: NSKeyValueObservation?
    private var subscriptions = Set<AnyCancellable>()
    private var artworkTask: Task<Void, Never>?
    private var artwork: MPMediaItemArtwork?
    private var resumeAfterInterruption = false
    @Published private(set) var isSeeking = false
    private var seekRevision = UUID()
    private var seekTimeout: Task<Void, Never>?

    init(normalizationDefaults: UserDefaults = .standard) {
        self.normalizationDefaults = normalizationDefaults
        self.childFriendly = normalizationDefaults.bool(forKey: "child-friendly-listening")
        self.normalizationMode = VolumeNormalization(rawValue: normalizationDefaults.string(forKey: "volume-normalization") ?? "") ?? .off
        timer = engine.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                if self.engine.currentItem != nil, let current = self.current, !ChildFriendlyPolicy.allows(current, enabled: self.childFriendly) {
                    self.loadCurrent()
                    return
                }
                if !self.isSeeking { self.elapsed = time.seconds.isFinite ? time.seconds : 0 }
                let duration = self.engine.currentItem?.duration.seconds ?? 0
                self.duration = duration.isFinite && duration > 0 ? duration : self.current?.duration ?? 0
                self.publishNowPlaying()
            }
        }
        timeObservation = engine.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] engine, _ in
            let status = engine.timeControlStatus
            Task { @MainActor in
                self?.isPlaying = status == .playing
                self?.isBuffering = status == .waitingToPlayAtSpecifiedRate
                self?.publishNowPlaying()
            }
        }
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }
        commands.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.toggle() }; return .success }
        commands.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        commands.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.previous() }; return .success }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(event.positionTime) }
            return .success
        }
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] notification in
                guard let self,
                      let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .began {
                    self.resumeAfterInterruption = self.engine.rate > 0
                    self.pause()
                } else {
                    let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                    if self.resumeAfterInterruption && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) { self.resume() }
                    self.resumeAfterInterruption = false
                }
            }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .AVPlayerItemPlaybackStalled)
            .receive(on: DispatchQueue.main).sink { [weak self] notification in
                guard let self, let item = notification.object as? AVPlayerItem,
                      self.engine.currentItem === item, let current = self.current,
                      self.downloads?.localURL(for: current) == nil, self.connection?.canStream(current) == false else { return }
                self.continueWithAvailableMusic()
            }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] notification in
                if notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    self?.pause()
                }
            }.store(in: &subscriptions)
    }

    func play(_ tracks: [MusicItem], startingAt: Int = 0, mixContext: MixContext? = nil, mixFeedback: [String: Int] = [:]) {
        guard tracks.indices.contains(startingAt) else { return }
        queueRevision = UUID()
        self.mixContext = mixContext
        self.mixFeedback = mixFeedback
        lastMixRatedTrack = nil
        queue = tracks
        index = startingAt
        loadCurrent()
    }
    func clearMixContext() {
        mixContext = nil
        mixFeedback = [:]
        lastMixRatedTrack = nil
    }
    func mixVote(for track: MusicItem) -> MixVote? { mixFeedback[track.id].flatMap(MixVote.init(rawValue:)) }
    @discardableResult
    func rateMixTrack(_ track: MusicItem, vote: MixVote?, recordUndo: Bool = true) async -> Bool {
        guard let mixContext, let client, !mixFeedbackSaving else { return false }
        let revision = queueRevision
        mixFeedbackSaving = true
        defer { mixFeedbackSaving = false }
        do {
            let source = client.isCombinedLibrary ? try client.sourceClient(for: track) : client
            guard source.session.connectionID == mixContext.account else { return false }
            let id = source.rawID(track.id, session: source.session)
            _ = try await source.companionRequest(base: mixContext.companion,
                path: "v1/mixes/\(mixContext.seedID)/feedback/\(id)", value: vote?.rawValue ?? 0)
            guard queueRevision == revision, self.mixContext == mixContext else { return false }
            if recordUndo { previousMixVote = mixVote(for: track); lastMixRatedTrack = track }
            else { lastMixRatedTrack = nil }
            mixFeedback[track.id] = vote?.rawValue
            if vote == .down {
                queue = Array(queue.prefix(index + 1)) + queue.dropFirst(index + 1).filter { $0.id != track.id }
                if current?.id == track.id { if index + 1 < queue.count { next() } else { pause() } }
            }
            return true
        } catch {
            if queueRevision == revision, self.mixContext == mixContext { self.error = error.localizedDescription }
            return false
        }
    }
    @discardableResult
    func undoMixRating() async -> Bool {
        guard let track = lastMixRatedTrack else { return false }
        return await rateMixTrack(track, vote: previousMixVote, recordUndo: false)
    }
    func playShuffled(_ tracks: [MusicItem], mode: ShuffleMode = .songs) {
        let playable = tracks.filter { ChildFriendlyPolicy.allows($0, enabled: childFriendly) && (connection?.canStream($0) != false || downloads?.localURL(for: $0) != nil) }
        guard !playable.isEmpty else { error = "There are no playable songs in this selection."; return }
        let shuffled = PlaybackOrder.shuffled(playable, mode: mode,
            avoidingFirstTrack: UserDefaults.standard.string(forKey: "last-shuffle-start"),
            avoidingFirstAlbum: UserDefaults.standard.string(forKey: "last-shuffle-album"))
        if let first = shuffled.first {
            UserDefaults.standard.set(first.id, forKey: "last-shuffle-start")
            UserDefaults.standard.set(PlaybackOrder.albumKey(first), forKey: "last-shuffle-album")
        }
        play(shuffled)
    }
    func jump(to index: Int) {
        guard queue.indices.contains(index), mixVote(for: queue[index]) != .down else { return }
        self.index = index
        loadCurrent()
    }
    private func loadCurrent() {
        guard let current else { return }
        if mixVote(for: current) == .down {
            pause(); engine.replaceCurrentItem(with: nil); next(); return
        }
        if !ChildFriendlyPolicy.allows(current, enabled: childFriendly) {
            // Check before creating an AVPlayerItem: no unreviewed audio may start.
            pause()
            engine.replaceCurrentItem(with: nil)
            if let next = queue.indices.first(where: {
                $0 > index && mixVote(for: queue[$0]) != .down && ChildFriendlyPolicy.allows(queue[$0], enabled: true) &&
                (connection?.canStream(queue[$0]) != false || downloads?.localURL(for: queue[$0]) != nil)
            }) {
                index = next
                loadCurrent()
            } else {
                error = "No reviewed child-friendly songs remain. Blocked, expired and unreviewed songs are skipped."
                isPlaying = false
                isBuffering = false
            }
            return
        }
        cancelSeek()
        wantsPlayback = false
        normalizationPreparing = false
        normalizationTask?.cancel()
        normalizationTap = nil
        artworkTask?.cancel()
        artwork = nil
        error = nil
        elapsed = 0
        duration = current.duration
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        let local = downloads?.localURL(for: current)
        guard let url = local ?? (connection?.canStream(current) == false ? nil : client?.streamURL(current)) else {
            pause()
            engine.replaceCurrentItem(with: nil)
            error = "This song is not downloaded. Only saved music is available without a connection."
            return
        }
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 30
        itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .failed {
                Task { @MainActor in
                    guard let self, self.engine.currentItem === item else { return }
                    self.pause()
                    let failure = item.error as NSError?
                    // Only show numeric diagnostics, never the token-bearing asset URL.
                    let code = failure.map { " (\($0.domain) \($0.code))" } ?? ""
                    if local != nil {
                        self.error = "This downloaded file could not be played\(code). Remove it and download it again when connected."
                        return
                    }
                    guard let client = self.client, self.connection?.isOffline != true else {
                        self.continueWithAvailableMusic()
                        return
                    }
                    self.error = "Playback failed\(code). Checking the server response…"
                    do {
                        let status = try await client.streamStatus(current)
                        guard self.engine.currentItem === item, self.error != nil else { return }
                        let reason: String
                        switch status {
                        case 401, 403: reason = "The server denied the audio request. Sign in again and check this user's playback/transcoding permissions."
                        case 404: reason = "The server could not find the audio stream. Check the file and server URL."
                        case 400: reason = "The server rejected the audio stream parameters."
                        case 500...599: reason = "The server failed to prepare the audio. Check Jellyfin's transcoding logs."
                        case 200...299: reason = "The server accepts the stream, but iOS could not play it. Check the audio format and server response."
                        default: reason = "The audio endpoint returned an unexpected response."
                        }
                        self.error = "\(reason) HTTP \(status)\(code)."
                    } catch {
                        guard self.engine.currentItem === item, self.error != nil else { return }
                        if let network = error as? URLError, network.code != .cancelled {
                            self.continueWithAvailableMusic()
                        } else {
                            self.error = "Could not reach the audio stream. Check your network, VPN, and server address\(code)."
                        }
                    }
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard self?.engine.currentItem === item else { return }
                self?.next()
            }
        }
        engine.replaceCurrentItem(with: item)
        publishNowPlaying()
        configureNormalization()
        resume()
        if let local = downloads?.artworkURL(for: current), let image = UIImage(contentsOfFile: local.path) {
            artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            publishNowPlaying()
        } else if connection?.canStream(current) != false, let client, let url = client.artworkURL(current) {
            artworkTask = Task { [weak self] in
                guard let (data, _) = try? await client.transport.data(from: url),
                      !Task.isCancelled, let image = UIImage(data: data) else { return }
                self?.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self?.publishNowPlaying()
            }
        }
    }
    /// On transport loss, keep the queue and continue with local songs or another reachable origin.
    func continueWithAvailableMusic() {
        if let key = current?.serverKey { connection?.report(server: key, reachable: false) }
        error = nil
        if let next = queue.indices.first(where: {
            $0 > index && mixVote(for: queue[$0]) != .down && ChildFriendlyPolicy.allows(queue[$0], enabled: childFriendly) && (downloads?.localURL(for: queue[$0]) != nil || connection?.canStream(queue[$0]) == true)
        }) {
            index = next
            loadCurrent()
        } else {
            pause()
            engine.replaceCurrentItem(with: nil)
        }
    }
    func resume() {
        guard current != nil else { return }
        if let current, mixVote(for: current) == .down || !ChildFriendlyPolicy.allows(current, enabled: childFriendly) {
            loadCurrent()
            return
        }
        guard engine.currentItem != nil else { loadCurrent(); return }
        wantsPlayback = true
        guard !normalizationPreparing else { return }
        if engine.currentItem?.status == .failed {
            loadCurrent()
            return
        }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            engine.play()
        } catch { self.error = "Could not start the audio session: \(error.localizedDescription)" }
    }
    func pause() { wantsPlayback = false; engine.pause() }
    func toggle() { engine.rate > 0 || isBuffering ? pause() : resume() }
    func next() {
        guard let next = queue.indices.first(where: { $0 > index && mixVote(for: queue[$0]) != .down && ChildFriendlyPolicy.allows(queue[$0], enabled: childFriendly) && (connection?.canStream(queue[$0]) != false || downloads?.localURL(for: queue[$0]) != nil) }) else { pause(); return }
        index = next
        loadCurrent()
    }
    func previous() {
        if elapsed > 3 { seek(0) }
        else if let previous = queue.indices.last(where: { $0 < index && mixVote(for: queue[$0]) != .down && ChildFriendlyPolicy.allows(queue[$0], enabled: childFriendly) && (connection?.canStream(queue[$0]) != false || downloads?.localURL(for: queue[$0]) != nil) }) { index = previous; loadCurrent() }
        else { seek(0) }
    }
    func seek(_ seconds: Double) {
        guard seconds.isFinite, duration.isFinite, duration > 0,
              let item = engine.currentItem, item.status == .readyToPlay else { return }
        cancelSeek()
        let revision = seekRevision
        let target = max(0, min(seconds, duration))
        isSeeking = true
        elapsed = target
        publishNowPlaying()
        // Coalesce scrubs and allow native sample/frame alignment, especially on streams.
        engine.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 0.1, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 0.1, preferredTimescale: 600)) { [weak self, weak item] finished in
            Task { @MainActor in
                guard let self, self.seekRevision == revision, self.engine.currentItem === item else { return }
                self.seekTimeout?.cancel()
                self.seekTimeout = nil
                self.isSeeking = false
                let actual = self.engine.currentTime().seconds
                if actual.isFinite { self.elapsed = actual }
                if !finished { self.error = "Could not move to that position. Try again when the song has loaded." }
                self.publishNowPlaying()
            }
        }
        seekTimeout = Task { [weak self, weak item] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, self.seekRevision == revision, self.engine.currentItem === item else { return }
            self.cancelSeek()
            let actual = self.engine.currentTime().seconds
            if actual.isFinite { self.elapsed = actual }
            self.error = "Seeking timed out. Check your connection or try a downloaded song."
            self.publishNowPlaying()
        }
    }
    private func cancelSeek() {
        seekRevision = UUID()
        seekTimeout?.cancel()
        seekTimeout = nil
        engine.currentItem?.cancelPendingSeeks()
        isSeeking = false
    }
    func stop() {
        normalizationTask?.cancel()
        normalizationRevision = UUID()
        normalizationTap = nil
        normalizationActive = false
        normalizationMessage = nil
        cancelSeek()
        queueRevision = UUID()
        pause()
        artworkTask?.cancel()
        itemObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        engine.replaceCurrentItem(with: nil)
        queue = []
        clearMixContext()
        elapsed = 0
        duration = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    private func configureNormalization() {
        normalizationTask?.cancel()
        normalizationRevision = UUID()
        let revision = normalizationRevision
        normalizationActive = false
        normalizationTap = nil
        normalizationMessage = nil
        normalizationPreparing = false
        guard let item = engine.currentItem, let current else { return }
        item.audioMix = nil
        guard normalizationMode != .off else {
            if wantsPlayback { resume() }
            return
        }
        let saved = downloads?.savedItem(id: current.id)
        guard let adjustment = normalizationMode.adjustment(for: current)
                ?? saved.flatMap({ normalizationMode.adjustment(for: $0) }) else {
            normalizationMessage = "No loudness data for this song."
            if wantsPlayback { resume() }
            return
        }
        normalizationPreparing = true
        engine.pause()
        normalizationTask = Task { [weak self, weak item] in
            guard let item else { return }
            do {
                guard let track = try await item.asset.loadTracks(withMediaType: .audio).first else {
                    throw NSError(domain: "TentacleNormalization", code: 1)
                }
                guard !Task.isCancelled, let self, self.engine.currentItem === item else { return }
                let tap = try NormalizationTap(track: track, decibels: adjustment) { [weak self, weak item] supported in
                    Task { @MainActor in
                        guard let self, self.normalizationRevision == revision, self.engine.currentItem === item else { return }
                        self.normalizationActive = supported
                        if !supported { self.normalizationMessage = "Normalization is unavailable for this audio format." }
                    }
                }
                self.normalizationTap = tap
                item.audioMix = tap.mix
                self.normalizationPreparing = false
                if self.wantsPlayback { self.resume() }
            } catch {
                guard !Task.isCancelled, let self, self.engine.currentItem === item else { return }
                self.normalizationMessage = "Normalization is unavailable for this song."
                self.normalizationPreparing = false
                if self.wantsPlayback { self.resume() }
            }
        }
    }
    private func publishNowPlaying() {
        guard let current else { return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: current.name,
            MPMediaItemPropertyArtist: current.subtitle, MPMediaItemPropertyAlbumTitle: current.album ?? "",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: engine.rate]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        let commands = MPRemoteCommandCenter.shared()
        commands.nextTrackCommand.isEnabled = index + 1 < queue.count
        commands.previousTrackCommand.isEnabled = true
        commands.changePlaybackPositionCommand.isEnabled = engine.currentItem?.status == .readyToPlay && duration > 0
    }
}
