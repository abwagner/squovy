import Foundation

@MainActor
enum CarPlayLibraryLoading {
    // Never let a server request hide music that is already on the phone.
    static func load(sections: [LibrarySection],
                     showSaved: @MainActor (LibrarySection) -> Void,
                     refresh: @escaping @MainActor (LibrarySection) async -> Void) async {
        guard !Task.isCancelled else { return }
        for section in sections { showSaved(section) }
        await withTaskGroup(of: Void.self) { group in
            for section in sections {
                group.addTask { @MainActor in
                    guard !Task.isCancelled else { return }
                    await refresh(section)
                }
            }
        }
    }

    static let transport: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 8
        return URLSession(configuration: configuration, delegate: SameOriginRedirects(), delegateQueue: nil)
    }()
}

#if CARPLAY
import CarPlay
import Combine
import OSLog

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var controller: CPInterfaceController?
    private var loadTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var libraryArtworkTasks: [LibrarySection: Task<Void, Never>] = [:]
    private let model = AppModel.shared
    // CarPlay uses the phone's engine and persisted normalization preference.
    // Keep one player so phone setting changes also affect an active CarPlay queue.
    var playbackPlayer: MusicPlayer { model.player }
    private var browsingClient: JellyfinClient? {
        guard let current = model.client else { return nil }
        var client = JellyfinClient(session: current.session, transport: CarPlayLibraryLoading.transport)
        client.librarySessions = current.librarySessions
        client.offlineItems = current.offlineItems
        client.offlineSongs = current.offlineSongs
        client.serverResult = current.serverResult
        return client
    }
    private var sessionObservation: AnyCancellable?
    private var downloadsObservation: AnyCancellable?
    private var connectionObservation: AnyCancellable?
    private var mixObservations: Set<AnyCancellable> = []
    private var mixLists: [(CPListTemplate, MusicItem)] = []
    private var recommendationsEnabled: Bool { UserDefaults.standard.bool(forKey: "recommendation-companion-enabled") }
    private lazy var mixControls = CarPlayMixControls(player: playbackPlayer,
        enabled: { [weak self] in self?.recommendationsEnabled == true },
        canConnect: { [weak self] in
            guard let self, self.model.client != nil, !self.model.connection.isOffline,
                  let address = UserDefaults.standard.string(forKey: "recommendation-companion-url"),
                  !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            return (try? JellyfinClient.serverURL(address)) != nil
        }, canStream: { [weak self] in self?.model.connection.canStream($0) == true },
        loading: { [weak self] in self?.model.instantMixLoading == true },
        startMix: { [weak self] in self?.startMix(from: $0) },
        showError: { [weak self] in self?.showError($0) })
    private var libraryPages: [LibrarySection: (template: CPListTemplate, page: ItemPage, start: Int, local: Bool)] = [:]
    private var knownTracks: [String: [MusicItem]] = [:]
    private var generation = UUID()
    private static let logger = Logger(subsystem: "tech.swagner.tentacle", category: "CarPlay")

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        controller = interfaceController
        sessionObservation = model.$session.removeDuplicates().dropFirst().sink { [weak self] _ in
            // Published sends before AppModel has finished switching its player/download account.
            Task { @MainActor in self?.knownTracks = [:]; self?.reload() }
        }
        downloadsObservation = model.downloads.$tracks.combineLatest(model.downloads.$collections)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main).sink { [weak self] _ in
                Task { @MainActor in self?.refreshLibraryViews() }
            }
        connectionObservation = model.connection.$isOffline.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        // Only observe control state, not the frequently changing playback clock.
        let player = playbackPlayer
        Publishers.MergeMany([
            player.$queue.map { _ in () }.eraseToAnyPublisher(),
            player.$index.map { _ in () }.eraseToAnyPublisher(),
            player.$mixContext.map { _ in () }.eraseToAnyPublisher(),
            player.$mixFeedback.map { _ in () }.eraseToAnyPublisher(),
            player.$mixFeedbackSaving.map { _ in () }.eraseToAnyPublisher(),
            player.$lastMixRatedTrack.map { _ in () }.eraseToAnyPublisher(),
            model.$instantMixLoading.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in () }.eraseToAnyPublisher()
        ]).sink { [weak self] _ in
            // @Published sends before storage changes; render on the next main-actor turn.
            Task { @MainActor in self?.refreshMixControls() }
        }.store(in: &mixObservations)
        reload()
    }
    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        guard controller === interfaceController else { return }
        loadTask?.cancel()
        artworkTask?.cancel()
        libraryArtworkTasks.values.forEach { $0.cancel() }
        libraryArtworkTasks = [:]
        generation = UUID()
        sessionObservation = nil
        downloadsObservation = nil
        connectionObservation = nil
        mixObservations.removeAll()
        mixLists = []
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([])
        knownTracks = [:]
        libraryPages = [:]
        controller = nil
    }
    func sceneDidBecomeActive(_ scene: UIScene) {
        guard let scene = scene as? CPTemplateApplicationScene else { return }
        // Recover an empty template stack when the system restores the CarPlay scene.
        if controller == nil {
            templateApplicationScene(scene, didConnect: scene.interfaceController)
        } else if controller?.rootTemplate == nil {
            reload()
        }
    }
    private func isCurrent(_ generation: UUID, session: ServerSession?) -> Bool {
        self.generation == generation && model.session == session && controller != nil
    }
    private func setRoot(_ template: CPTemplate, on controller: CPInterfaceController) {
        let generation = generation
        controller.setRootTemplate(template, animated: false) { [weak self] success, error in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                if !success {
                    // Log only the numeric system diagnostic, never library or account information.
                    Self.logger.error("Root template presentation failed (code: \((error as NSError?)?.code ?? 0))")
                }
            }
        }
    }
    private func reload() {
        guard let controller else { return }
        loadTask?.cancel()
        artworkTask?.cancel()
        libraryArtworkTasks.values.forEach { $0.cancel() }
        libraryArtworkTasks = [:]
        generation = UUID()
        let generation = generation
        let session = model.session
        libraryPages = [:]
        mixLists = []
        refreshMixControls()
        guard model.client != nil || !model.downloads.savedTracks.isEmpty else {
            let row = CPListItem(text: "Sign in on your iPhone", detailText: "Your library will appear here after sign-in.")
            setRoot(CPListTemplate(title: "Squovy", sections: [CPListSection(items: [row])]), on: controller)
            return
        }
        let tabs = LibrarySection.allCases.map { section in
            let list = CPListTemplate(title: section.rawValue, sections: [CPListSection(items: [CPListItem(text: "Loading…", detailText: nil)])])
            list.tabTitle = section.rawValue
            list.tabImage = UIImage(systemName: section.symbol)
            return list
        }
        setRoot(CPTabBarTemplate(templates: tabs), on: controller)
        loadTask = Task {
            let templates = Dictionary(uniqueKeysWithValues: zip(LibrarySection.allCases, tabs))
            await CarPlayLibraryLoading.load(sections: LibrarySection.allCases, showSaved: { section in
                guard self.isCurrent(generation, session: session), let template = templates[section] else { return }
                self.renderPage(self.model.downloads.offlinePage(section: section), section: section,
                                into: template, start: 0, local: true)
            }, refresh: { section in
                guard self.isCurrent(generation, session: session), let template = templates[section] else { return }
                await self.loadPage(section, into: template, start: 0, generation: generation, session: session)
            })
        }
    }
    private func refreshLibraryViews() {
        for (section, entry) in libraryPages {
            let page = entry.local ? model.downloads.offlinePage(section: section, start: entry.start) : entry.page
            renderPage(page, section: section, into: entry.template, start: entry.start, local: entry.local)
        }
    }
    private func decorate(_ row: CPListItem, for item: MusicItem, savedIDs: Set<String>? = nil) {
        let availability = model.downloads.offlineAvailability(for: item, knownTracks: knownTracks[item.libraryRowID], savedIDs: savedIDs)
        switch availability {
        case .none: break
        case .partial:
            row.setAccessoryImage(UIImage(systemName: "circle.lefthalf.filled"))
            row.setDetailText([item.subtitle, "Saved songs available"].filter { !$0.isEmpty }.joined(separator: " • "))
        case .complete:
            row.setAccessoryImage(UIImage(systemName: "checkmark.circle.fill"))
            row.setDetailText([item.subtitle, "Downloaded"].filter { !$0.isEmpty }.joined(separator: " • "))
        }
    }
    private func loadPage(_ section: LibrarySection, into template: CPListTemplate, start: Int,
                          generation: UUID, session: ServerSession?) async {
        do {
            let page: ItemPage
            var local = model.connection.isOffline
            if local {
                page = model.downloads.offlinePage(section: section, start: start)
            } else {
                do {
                    guard let client = browsingClient else { return }
                    page = try await client.page(section: section, start: start)
                } catch {
                    let saved = model.downloads.offlinePage(section: section, start: start)
                    guard saved.totalRecordCount > 0 else { throw error }
                    page = saved
                    local = true
                }
            }
            guard !Task.isCancelled, isCurrent(generation, session: session) else { return }
            renderPage(page, section: section, into: template, start: start, local: local)
        } catch {
            guard !Task.isCancelled, isCurrent(generation, session: session) else { return }
            let retry = CPListItem(text: "Could not load music", detailText: "Tap to retry. Check your iPhone if your session expired.")
            retry.handler = { [weak self] _, complete in
                Task { @MainActor in
                    defer { complete() }
                    guard let self, self.isCurrent(generation, session: session) else { return }
                    await self.loadPage(section, into: template, start: start, generation: generation, session: session)
                }
            }
            template.updateSections([CPListSection(items: [retry])])
        }
    }
    private func renderPage(_ page: ItemPage, section: LibrarySection, into template: CPListTemplate, start: Int, local: Bool) {
        libraryPages[section] = (template, page, start, local)
        let generation = generation
        let session = model.session
        libraryArtworkTasks[section]?.cancel()
        var artworkRows: [(MusicItem, CPListItem)] = []
        let availableTrackIDs = Set(model.downloads.tracks.values.compactMap { record in
            model.downloads.localURL(for: record.item) == nil ? nil : record.item.id
        })
        func makeRow(_ item: MusicItem, localSelection: Bool) -> CPListItem {
            let row = CPListItem(text: item.name, detailText: item.subtitle, image: UIImage(systemName: section.symbol))
            artworkRows.append((item, row))
            decorate(row, for: item, savedIDs: availableTrackIDs)
            row.handler = { [weak self] _, complete in
                guard let self, self.isCurrent(generation, session: session) else { complete(); return }
                Task { @MainActor in
                    defer { complete() }
                    do {
                        let tracks: [MusicItem]
                        var usedLocal = localSelection || self.model.connection.isOffline
                        if usedLocal {
                            tracks = self.model.downloads.offlineTracks(in: item)
                        } else {
                            do {
                                guard let client = self.browsingClient else { self.showError(); return }
                                tracks = try await client.tracks(in: item)
                            } catch {
                                let saved = self.model.downloads.offlineTracks(in: item)
                                guard !saved.isEmpty else { throw error }
                                tracks = saved
                                usedLocal = true
                            }
                        }
                        guard self.isCurrent(generation, session: session) else { return }
                        guard !tracks.isEmpty else { self.showError("No music in this selection."); return }
                        if !usedLocal {
                            self.knownTracks[item.libraryRowID] = tracks
                            self.decorate(row, for: item)
                        }
                        self.showTracks(tracks, title: item.name)
                    } catch {
                        if self.isCurrent(generation, session: session) { self.showError() }
                    }
                }
            }
            return row
        }
        let pageItems = Dictionary(page.items.map { ($0.libraryRowID, $0) }, uniquingKeysWith: { first, _ in first })
        let saved = model.downloads.offlinePage(section: section).items.map { pageItems[$0.libraryRowID] ?? $0 }
        let savedIDs = Set(saved.map(\.libraryRowID))
        var rows = (local ? page.items : page.items.filter { !savedIDs.contains($0.libraryRowID) })
            .map { makeRow($0, localSelection: local) }
        if start + page.items.count < page.totalRecordCount && !page.items.isEmpty {
            let more = CPListItem(text: "More \(section.rawValue.lowercased())", detailText: nil)
            more.handler = { [weak self] _, complete in
                Task { @MainActor in
                    defer { complete() }
                    guard let self, self.isCurrent(generation, session: session) else { return }
                    await self.loadPage(section, into: template, start: start + page.items.count, generation: generation, session: session)
                }
            }
            rows.append(more)
        }
        var sections: [CPListSection] = []
        if !local && !saved.isEmpty {
            sections.append(CPListSection(items: saved.map { makeRow($0, localSelection: false) },
                header: "Available offline", sectionIndexTitle: nil))
        }
        if !rows.isEmpty {
            sections.append(CPListSection(items: rows,
                header: local ? (model.connection.isOffline ? "Offline • Saved songs only" : "Saved songs")
                    : (saved.isEmpty ? nil : "Library"), sectionIndexTitle: nil))
        }
        if sections.isEmpty {
            let row = CPListItem(text: local ? "No downloaded \(section.rawValue.lowercased())" : "Nothing here yet",
                detailText: local ? "Save music on your iPhone to listen offline." : nil)
            row.isEnabled = false
            sections = [CPListSection(items: [row])]
        }
        template.updateSections(sections)
        libraryArtworkTasks[section] = loadArtwork(artworkRows, generation: generation, session: session)
    }
    private func showTracks(_ tracks: [MusicItem], title: String) {
        artworkTask?.cancel()
        let generation = generation
        let session = model.session
        let play = CPListItem(text: "Play all", detailText: "\(tracks.count) tracks", image: UIImage(systemName: "play.fill"))
        play.handler = { [weak self] _, complete in
            guard let self, self.isCurrent(generation, session: session) else { complete(); return }
            self.playbackPlayer.play(tracks)
            self.controller?.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
            complete()
        }
        let shuffle = CPListItem(text: "Shuffle", detailText: "All songs", image: UIImage(systemName: "shuffle"))
        shuffle.handler = { [weak self] _, complete in
            guard let self, self.isCurrent(generation, session: session) else { complete(); return }
            self.playbackPlayer.playShuffled(tracks, mode: .songs)
            self.controller?.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
            complete()
        }
        // Both actions queue the entire selection, including songs beyond the visible rows.
        let visibleTracks = Array(tracks.prefix(CPListTemplate.maximumItemCount - 2))
        let rows = visibleTracks.enumerated().map { index, track in
            let row = CPListItem(text: track.name, detailText: track.subtitle, image: UIImage(systemName: "music.note"))
            if model.downloads.localURL(for: track) != nil {
                row.setAccessoryImage(UIImage(systemName: "checkmark.circle.fill"))
            }
            row.handler = { [weak self] _, complete in
                guard let self, self.isCurrent(generation, session: session) else { complete(); return }
                self.playbackPlayer.play(tracks, startingAt: index)
                self.controller?.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
                complete()
            }
            return row
        }
        let template = CPListTemplate(title: title, sections: [CPListSection(items: [play, shuffle] + rows)])
        if let seed = tracks.first {
            mixLists.append((template, seed))
            // CarPlay's navigation stack is bounded; don't retain old lists indefinitely.
            if mixLists.count > 5 { mixLists.removeFirst() }
        }
        refreshMixControls()
        controller?.pushTemplate(template, animated: true, completion: nil)
        // Present the list before requesting images. The actor shares bounded network
        // work and persistent thumbnails across lists and CarPlay connections.
        artworkTask = loadArtwork(Array(zip(visibleTracks, rows)), generation: generation, session: session)
    }
    private func refreshMixControls() {
        guard controller != nil else { return }
        CPNowPlayingTemplate.shared.updateNowPlayingButtons(mixControls.buttons())
        for (template, seed) in mixLists {
            guard recommendationsEnabled else { template.trailingNavigationBarButtons = []; continue }
            let generation = generation
            let session = model.session
            let button = CPBarButton(title: "AudioMuse mix") { [weak self] _ in
                guard let self, self.isCurrent(generation, session: session) else { return }
                self.startMix(from: seed)
            }
            button.isEnabled = mixControls.canStartMix && model.connection.canStream(seed)
            template.trailingNavigationBarButtons = [button]
        }
    }
    private func startMix(from seed: MusicItem) {
        guard mixControls.canStartMix, model.connection.canStream(seed) else { return }
        let generation = generation
        let session = model.session
        model.startInstantMix(from: seed) { [weak self] success in
            guard let self, self.isCurrent(generation, session: session), self.recommendationsEnabled else { return }
            if success {
                if !(self.controller?.topTemplate is CPNowPlayingTemplate) {
                    self.controller?.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
                }
            } else { self.showError(self.model.error ?? "Could not create an AudioMuse mix.") }
        }
        refreshMixControls()
    }
    private func loadArtwork(_ rows: [(MusicItem, CPListItem)], generation: UUID, session: ServerSession?) -> Task<Void, Never> {
        Task { [weak self] in
            for (track, row) in rows {
                guard let self, !Task.isCancelled, self.isCurrent(generation, session: session) else { return }
                let localURL = self.model.downloads.artworkURL(for: track)
                let url = localURL ?? (self.model.connection.canStream(track)
                    ? self.model.client?.artworkURL(track, maxWidth: 160) : nil)
                guard let url else { continue }
                guard let image = await CarPlayArtworkStore.shared.image(at: url),
                      !Task.isCancelled, self.isCurrent(generation, session: session) else { continue }
                row.setImage(image)
            }
        }
    }
    private func showError(_ message: String = "Check your connection and sign-in on your iPhone.") {
        controller?.presentTemplate(CPAlertTemplate(titleVariants: [message], actions: [CPAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.controller?.dismissTemplate(animated: true, completion: nil)
        }]), animated: true, completion: nil)
    }
}
#endif
