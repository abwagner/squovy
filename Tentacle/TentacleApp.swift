import SwiftUI
import AppIntents

@main
struct TentacleApp: App {
    init() { TentacleShortcuts.updateAppShortcutParameters() }
    @UIApplicationDelegateAdaptor(TentacleAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = AppModel.shared
    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(model).environmentObject(model.player).environmentObject(model.downloads).environmentObject(model.connection)
                .background(ShakeReportDetector())
                .tint(.mint)
                .preferredColorScheme(.dark)
                .onAppear { model.offlineSync.setForeground(scenePhase == .active) }
                .onChange(of: scenePhase) { _, phase in
                    model.offlineSync.setForeground(phase == .active)
                    if phase == .background { OfflineRefreshScheduler.schedule() }
                }
        }
    }

}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: MusicPlayer
    @EnvironmentObject var downloads: DownloadStore
    @EnvironmentObject var connection: ConnectionStatus
    @State private var showPlayer = false
    @State private var selectedTab = LibrarySection.playlists.rawValue
    @AppStorage("startup-page") private var startupPage = StartupPage.playlists
    @State private var startupApplied = false
    var body: some View {
        Group {
            if model.session != nil {
                if #available(iOS 26.1, *) {
                    libraryTabs
                        .tabBarMinimizeBehavior(.never)
                        .tabViewBottomAccessory(isEnabled: player.current != nil) { miniPlayer }
                } else {
                    VStack(spacing: 0) {
                        libraryTabs
                        miniPlayer
                    }
                }
            } else { LoginView() }
        }
        .onAppear {
            applyStartupPage()
            if model.shortcutPlaybackRequest != nil { showPlayer = true }
        }
        .onChange(of: model.session) { _, session in
            showPlayer = false
            if session != nil { applyStartupPage() }
        }
        .onChange(of: model.shortcutPlaybackRequest) { _, request in
            if request != nil { showPlayer = true }
        }
        .sheet(isPresented: $showPlayer) { NowPlayingView() }
        .alert("Downloads", isPresented: Binding(get: { downloads.error != nil }, set: { if !$0 { downloads.error = nil } })) {
            Button("OK") { downloads.error = nil }
        } message: { Text(downloads.error ?? "") }
        .alert("Playback", isPresented: Binding(get: { player.error != nil }, set: { if !$0 { player.error = nil } })) {
            Button("OK") { player.error = nil }
        } message: { Text(player.error ?? "") }
        .alert("Squovy", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
    private func applyStartupPage() {
        guard !startupApplied, model.session != nil else { return }
        startupApplied = true
        selectedTab = startupPage.tab
    }
    private var libraryTabs: some View {
                TabView(selection: $selectedTab) {
                    ForEach(LibrarySection.allCases) { section in
                        NavigationStack { LibraryView(section: section).safeAreaInset(edge: .top, spacing: 0) { OfflineBanner() } }
                            .tabItem { Label(section.rawValue, systemImage: section.symbol) }
                            .tag(section.rawValue)
                    }
                    NavigationStack { SettingsView().safeAreaInset(edge: .top, spacing: 0) { OfflineBanner() } }
                        .tabItem { Label("Settings", systemImage: "gearshape") }
                        .tag("Settings")
                }
                .toolbar(.visible, for: .tabBar)
                .id(model.session?.token)
    }
    @ViewBuilder private var miniPlayer: some View {
        if let track = player.current {
            HStack(spacing: 12) {
                Button { showPlayer = true } label: {
                    HStack {
                        Artwork(item: track).frame(width: 36, height: 36)
                        VStack(alignment: .leading) {
                            Text(track.name).font(.subheadline.bold()).lineLimit(1)
                            Text(track.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying || player.isBuffering ? "pause.fill" : "play.fill")
                        .frame(width: 44, height: 44)
                }.accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Button { player.next() } label: { Image(systemName: "forward.end.fill").frame(width: 44, height: 44) }
                    .disabled(player.index + 1 >= player.queue.count).accessibilityLabel("Next track")
            }.padding(.horizontal, 12).padding(.vertical, 2).background(.ultraThinMaterial)
        }
    }

}

struct LoginView: View {
    @EnvironmentObject var model: AppModel
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    @State private var quickConnect: QuickConnectDestination?
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Image(systemName: "waveform.circle.fill").font(.system(size: 72)).foregroundStyle(.mint).padding(.top, 35)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Your music.\nAlong for the ride.").font(.system(size: 36, weight: .bold, design: .rounded))
                        Text("Connect Squovy to your Jellyfin server.").foregroundStyle(.secondary)
                    }
                    VStack(spacing: 16) {
                        TextField("https://your-jellyfin-server", text: $server)
                            .keyboardType(.URL).textContentType(.URL).accessibilityLabel("Server URL")
                        TextField("Username", text: $username).textContentType(.username)
                        SecureField("Password", text: $password).textContentType(.password)
                    }.textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                    if let error { Text(error).font(.callout).foregroundStyle(.red).accessibilityIdentifier("login-error") }
                    Button {
                        busy = true
                        error = nil
                        Task {
                            defer { busy = false }
                            do {
                                try await model.signIn(server: server, username: username, password: password)
                                password = ""
                            } catch { self.error = error.localizedDescription }
                        }
                    } label: {
                        Text(busy ? "Connecting…" : "Connect to Jellyfin")
                            .bold()
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .overlay(alignment: .leading) {
                                if busy { ProgressView().padding(.leading, 4) }
                            }
                    }.buttonStyle(.borderedProminent).disabled(busy || server.isEmpty || username.isEmpty)
                    Button("Sign in with Quick Connect") {
                        error = nil
                        do {
                            let url = try JellyfinClient.serverURL(server)
                            password = ""
                            quickConnect = QuickConnectDestination(server: url)
                        } catch { self.error = error.localizedDescription }
                    }.buttonStyle(.bordered).frame(maxWidth: .infinity)
                        .disabled(busy || server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Text("Your session is stored in this iPhone’s Keychain. Your password is never saved.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(28).frame(maxWidth: 520)
                    .frame(maxWidth: .infinity, alignment: .center)
            }.navigationTitle("Squovy").navigationBarTitleDisplayMode(.inline)
                .sheet(item: $quickConnect) { destination in
                    QuickConnectView(server: destination.server)
                }
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var downloads: DownloadStore
    @EnvironmentObject var connection: ConnectionStatus
    let section: LibrarySection
    @AppStorage("artists-library-order") private var artistOrder = LibrarySort.name
    @AppStorage("albums-library-order") private var albumOrder = LibrarySort.name
    private var sort: LibrarySort { section == .artists ? artistOrder : section == .albums ? albumOrder : .name }
    private var sortSelection: Binding<LibrarySort> {
        Binding(get: { sort }, set: { if section == .artists { artistOrder = $0 } else { albumOrder = $0 } })
    }
    @State private var items: [MusicItem] = []
    @State private var total = 0
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var busy = false
    @State private var error: String?
    @State private var generation = UUID()
    @State private var showingOffline = false
    @State private var showingNewPlaylist = false
    private var visibleItems: [MusicItem] {
        items.filter { connection.canStream($0) || !downloads.offlineTracks(in: $0).isEmpty }
    }

    var body: some View {
        List {
            if let error {
                Section { Text(error).foregroundStyle(.red); Button("Try again") { Task { await reload() } } }
            }
            if busy && items.isEmpty { ProgressView("Loading your library…") }
            if !busy && error == nil && visibleItems.isEmpty {
                ContentUnavailableView("No \(section.rawValue.lowercased())", systemImage: section.symbol,
                    description: Text(search.isEmpty ? (showingOffline ? "Download music while connected to listen here offline." : "Check that your Jellyfin account has a music library.") : "Try another search."))
            }
            ForEach(visibleItems, id: \.libraryRowID) { item in
                NavigationLink { TrackListView(item: item, offlineTracks: (showingOffline || !connection.canStream(item)) ? downloads.offlineTracks(in: item) : nil) } label: {
                    HStack(spacing: 14) {
                        Artwork(item: item).frame(width: 64, height: 64)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.name).font(.headline)
                            Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            if !model.serverLabel(for: item).isEmpty {
                                Text(model.serverLabel(for: item)).font(.caption).foregroundStyle(.secondary)
                            }
                            OfflineItemSummary(item: item)
                        }.padding(.vertical, 5)
                    }
                }
            }
            if items.count < total {
                Button { Task { await loadMore() } } label: {
                    HStack {
                        Spacer(minLength: 0)
                        if busy { ProgressView() } else { Text("Load more (\(items.count) of \(total))") }
                        Spacer(minLength: 0)
                    }.frame(minHeight: 44)
                }.disabled(busy)
            }
        }
        .listStyle(.plain).navigationTitle(section.rawValue)
        .toolbar {
            if section == .playlists {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        searchFocused = false
                        showingNewPlaylist = true
                    } label: {
                        Label("New Playlist", systemImage: "plus")
                    }
                    .disabled(connection.isOffline || model.servers.isEmpty)
                }
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Sort by", selection: sortSelection) {
                            ForEach(LibrarySort.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: { Label(sort.rawValue, systemImage: "arrow.up.arrow.down") }
                        .accessibilityLabel("Sort \(section.rawValue.lowercased())")
                        .accessibilityValue(sort.rawValue)
                }
            }
        }
        .sheet(isPresented: $showingNewPlaylist) {
            NewPlaylistView {
                if search.isEmpty {
                    Task { await reload() }
                } else {
                    search = ""
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar, .tabBar)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search \(section.rawValue.lowercased())", text: $search)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onSubmit { searchFocused = false }
                    .accessibilityLabel("Search \(section.rawValue.lowercased())")
                if searchFocused {
                    Button("Done") { searchFocused = false }
                        .buttonStyle(.plain).foregroundStyle(.mint)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("Dismiss search keyboard")
                }
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                    }.buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .padding(.leading, 12).padding(.trailing, search.isEmpty ? 12 : 0)
            .frame(minHeight: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.bar)
        }
        .keyboardSafeScrolling()
        .task(id: search + "|" + String(connection.isOffline) + "|" + connection.refreshID.uuidString + "|" + sort.rawValue) {
            do {
                if !connection.isOffline { try await Task.sleep(for: .milliseconds(300)) }
                await reload()
            } catch { }
        }
        .onChange(of: downloads.tracks.keys.sorted()) { _, _ in
            if showingOffline || connection.isOffline { Task { await reload() } }
        }
        .refreshable {
            await CombinedLibraryCache.shared.invalidate()
            if let session = model.session { await MetadataMusicCache.shared.invalidate(for: session) }
            connection.retry(); await reload(); await model.offlineSync.sync(force: true)
        }
    }
    private func reload() async {
        let id = UUID()
        generation = id
        busy = true
        error = nil
        if connection.isOffline {
            let page = downloads.offlinePage(section: section, search: search, sort: sort)
            items = section == .artists ? deduplicatedArtists(page.items) : page.items
            total = page.totalRecordCount
            showingOffline = true
            busy = false
            return
        }
        if items.isEmpty {
            let saved = downloads.offlinePage(section: section, search: search, sort: sort)
            items = saved.items
        }
        do {
            guard let client = model.client else { return }
            let page = try await client.page(section: section, search: search, sort: sort)
            guard generation == id, !Task.isCancelled else { return }
            items = section == .artists ? deduplicatedArtists(page.items) : page.items
            total = page.totalRecordCount
            showingOffline = false
        } catch {
            guard generation == id, !Task.isCancelled else { return }
            if !downloads.savedTracks.isEmpty {
                let page = downloads.offlinePage(section: section, search: search, sort: sort)
                items = section == .artists ? deduplicatedArtists(page.items) : page.items
                total = page.totalRecordCount
                showingOffline = true
            } else { self.error = error.localizedDescription }
        }
        if generation == id { busy = false }
    }
    private func loadMore() async {
        let id = generation
        busy = true
        do {
            let page: ItemPage
            if showingOffline {
                page = downloads.offlinePage(section: section, start: items.count, search: search, sort: sort)
            } else if let client = model.client {
                page = try await client.page(section: section, start: items.count, search: search, sort: sort)
            } else { busy = false; return }
            guard id == generation else { return }
            let ids = Set(items.map(\.id))
            if section == .artists { items = deduplicatedArtists(items + page.items) }
            else { items += page.items.filter { !ids.contains($0.id) } }
            total = page.totalRecordCount
        } catch { if id == generation { self.error = error.localizedDescription } }
        if id == generation { busy = false }
    }
}

struct TrackListView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var player: MusicPlayer
    @EnvironmentObject var downloads: DownloadStore
    @EnvironmentObject var connection: ConnectionStatus
    let item: MusicItem
    var offlineTracks: [MusicItem]? = nil
    @State private var tracks: [MusicItem] = []
    @State private var busy = true
    @State private var error: String?
    @State private var editError: String?
    @State private var removing = false
    @State private var remotePlaylist = false
    @State private var remoteTracksLoaded = false
    @State private var albumToOpen: MusicItem?
    @State private var showAlbum = false
    @State private var loadGeneration = UUID()
    @State private var addition: PlaylistAddition?
    @State private var selecting = false
    @State private var selectedTracks: Set<Int> = []
    @State private var playlistMessage: String?
    @State private var shuffleMode = ShuffleMode.songs
    @State private var trackSort = PlaylistTrackSort.playlist
    private var displayedTracks: [MusicItem] {
        let playable = tracks.filter { connection.canStream($0) || downloads.localURL(for: $0) != nil }
        return playlist == nil ? playable : trackSort.ordered(playable)
    }
    private var playlist: MusicItem? {
        if item.type == "Playlist" { return item }
        if let collection = downloads.collection(for: item), downloads.kind(of: collection) == .playlist {
            return .playlist(id: collection.id, name: collection.name)
        }
        return nil
    }
    private func canRemove(_ track: MusicItem) -> Bool {
        playlist != nil && remotePlaylist && connection.canStream(item) && !busy && !removing &&
            !(track.playlistItemId ?? "").isEmpty && model.client != nil
    }
    var body: some View {
        List {
            Section {
                VStack(spacing: 16) {
                    Artwork(item: item).frame(width: 210, height: 210)
                    Text(item.subtitle).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack {
                        Button { player.play(displayedTracks) } label: { Text("Play") }
                        Button { player.playShuffled(displayedTracks, mode: playlist == nil ? .songs : shuffleMode) } label: { Text("Shuffle") }
                    }.buttonStyle(AlbumActionStyle()).disabled(displayedTracks.isEmpty || selecting)
                    if playlist != nil {
                        HStack {
                            Text("Shuffle by").font(.subheadline)
                            Picker("Shuffle by", selection: $shuffleMode) {
                                ForEach(ShuffleMode.allCases) { Text($0.rawValue).tag($0) }
                            }.pickerStyle(.segmented)
                        }
                    }
                    InstantMixButton(item: playlist ?? item).buttonStyle(.bordered)
                    if model.instantMixLoading { ProgressView("Creating Instant Mix…").font(.caption) }
                    OfflineCollectionControls(item: playlist ?? item, items: tracks, canSave: remoteTracksLoaded && !busy)
                    if playlist != nil && !remotePlaylist && !busy {
                        Text("Connect to Jellyfin and refresh to edit this playlist.").font(.caption).foregroundStyle(.secondary)
                    }
                    if removing { ProgressView("Removing from playlist…") }
                }.frame(maxWidth: .infinity).padding(.vertical)
            }.listRowBackground(Color.clear)
            if busy { ProgressView("Loading tracks…") }
            if let playlistMessage {
                HStack {
                    Text(playlistMessage).foregroundStyle(.mint)
                    Spacer()
                    Button { self.playlistMessage = nil } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Dismiss confirmation")
                }
            }
            if let error { Text(error).foregroundStyle(.red); Button("Retry") { Task { await load() } } }
            if !busy && error == nil && tracks.isEmpty { Text("No playable music in this selection.").foregroundStyle(.secondary) }
            ForEach(Array(displayedTracks.enumerated()), id: \.offset) { index, track in
                Button {
                    if selecting {
                        if selectedTracks.contains(index) { selectedTracks.remove(index) }
                        else { selectedTracks.insert(index) }
                    } else { player.play(displayedTracks, startingAt: index) }
                } label: {
                    HStack(spacing: 12) {
                        if selecting {
                            Image(systemName: selectedTracks.contains(index) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selectedTracks.contains(index) ? Color.mint : .secondary)
                        }
                        if playlist != nil {
                            Artwork(item: track, cornerRadius: 4, imageWidth: 96)
                                .frame(width: 28, height: 28).accessibilityHidden(true)
                        } else {
                            Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 25)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.name).foregroundStyle(player.current?.id == track.id ? Color.mint : .primary)
                            Text(track.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if downloads.localURL(for: track) != nil {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.mint).accessibilityLabel("Downloaded")
                        }
                        Text(clockText(track.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }.padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .contextMenu {
                        if !selecting {
                        InstantMixButton(item: track)
                        if playlist == nil {
                            Button { addition = PlaylistAddition(tracks: [track]) } label: {
                                Label("Add to Playlist", systemImage: "text.badge.plus")
                            }.disabled(connection.isOffline || model.client == nil)
                        }
                        if let album = track.albumItem, album.id != item.id {
                            Button { albumToOpen = album; showAlbum = true } label: {
                                Label("Open Album", systemImage: "square.stack")
                            }
                        }
                        if playlist != nil {
                            Button(role: .destructive) { Task { await remove(track) } } label: {
                                Label("Remove from Playlist", systemImage: "text.badge.minus")
                            }.disabled(!canRemove(track))
                        }
                        if downloads.localURL(for: track) != nil {
                            Button(role: .destructive) { downloads.remove(track) } label: {
                                Label("Remove download", systemImage: "trash")
                            }
                                .disabled(downloads.isDownloading || !downloads.canRemoveDownload(track))
                        } else {
                            Button("Download song") {
                                if let client = model.client { downloads.start([track], collection: track, client: client) }
                            }.disabled(downloads.isTrackQueued(track.id))
                        }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if canRemove(track) {
                            Button(role: .destructive) { Task { await remove(track) } } label: {
                                Label("Remove", systemImage: "text.badge.minus")
                            }.tint(.red).accessibilityLabel("Remove from Playlist")
                        }
                    }
            }
        }.navigationTitle(item.name).navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar, .tabBar)
            .toolbar {
                if playlist != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Picker("Sort songs", selection: $trackSort) {
                                ForEach(PlaylistTrackSort.allCases) { Text($0.rawValue).tag($0) }
                            }
                        } label: { Label("Sort songs", systemImage: "arrow.up.arrow.down") }
                            .accessibilityValue(trackSort.rawValue)
                    }
                }
                if playlist == nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(selecting ? "Done" : "Select") {
                            selecting.toggle()
                            selectedTracks.removeAll()
                        }.disabled(tracks.isEmpty || busy)
                    }
                    if selecting {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(selectedTracks.count == tracks.count ? "Deselect All" : "Select All") {
                                selectedTracks = selectedTracks.count == tracks.count ? [] : Set(tracks.indices)
                            }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    HStack {
                        Text("\(selectedTracks.count) selected").font(.subheadline)
                        Spacer()
                        Button {
                            addition = PlaylistAddition(tracks: tracks.enumerated().compactMap { selectedTracks.contains($0.offset) ? $0.element : nil })
                        } label: { Label("Add to Playlist", systemImage: "text.badge.plus") }
                            .buttonStyle(.borderedProminent)
                            .disabled(selectedTracks.isEmpty || connection.isOffline || model.client == nil)
                    }.padding().background(.bar)
                }
            }
            .sheet(item: $addition) { request in
                PlaylistPicker(tracks: request.tracks) { name in
                    playlistMessage = request.tracks.count == 1 ? "Added song to \(name)." : "Added \(request.tracks.count) songs to \(name)."
                    selecting = false
                    selectedTracks.removeAll()
                }
            }
            .navigationDestination(isPresented: $showAlbum) {
                if let albumToOpen { TrackListView(item: albumToOpen) }
            }
            .alert("Playlist", isPresented: Binding(get: { editError != nil }, set: { if !$0 { editError = nil } })) {
                Button("OK") { editError = nil }
            } message: { Text(editError ?? "") }
            .task(id: connection.isOffline) {
                if let playlist {
                    shuffleMode = PlaylistPlaybackPreferences.mode(for: playlist.id, session: model.session)
                    trackSort = PlaylistTrackSort.saved(for: playlist.id, session: model.session)
                }
                await load()
            }
            .onChange(of: shuffleMode) { _, mode in
                if let playlist { PlaylistPlaybackPreferences.set(mode, for: playlist.id, session: model.session) }
            }
            .onChange(of: trackSort) { _, sort in
                if let playlist { sort.save(for: playlist.id, session: model.session) }
            }
            .refreshable { await load() }
            .onChange(of: downloads.tracks.keys.sorted()) { _, _ in
                if !remoteTracksLoaded || connection.isOffline { tracks = tracks.filter { downloads.localURL(for: $0) != nil } }
            }
    }
    private func load() async {
        guard !removing else { return }
        selecting = false
        selectedTracks.removeAll()
        let generation = UUID()
        loadGeneration = generation
        busy = true
        remotePlaylist = false
        remoteTracksLoaded = false
        error = nil
        defer { if loadGeneration == generation { busy = false } }
        tracks = (offlineTracks ?? downloads.offlineTracks(in: item)).filter { downloads.localURL(for: $0) != nil }
        if connection.isOffline || (!connection.canStream(item) && item.serverKey != nil) { tracks = downloads.offlineTracks(in: item); return }
        do {
            guard let client = model.client else { tracks = []; return }
            let loaded = try await client.tracks(in: playlist ?? item)
            guard model.session == client.session, loadGeneration == generation, !Task.isCancelled else { return }
            tracks = loaded
            if item.serverKey != nil, let saved = downloads.collection(for: playlist ?? item) {
                downloads.refreshSavedCollection(saved, items: loaded, client: client)
            }
            remoteTracksLoaded = true
            remotePlaylist = playlist != nil
        }
        catch {
            guard loadGeneration == generation, !Task.isCancelled else { return }
            let saved = downloads.offlineTracks(in: item)
            if saved.isEmpty { self.error = error.localizedDescription }
            else { tracks = saved }
        }
    }
    private func remove(_ track: MusicItem) async {
        guard canRemove(track), let playlist, let client = model.client else { return }
        removing = true
        defer { removing = false }
        do {
            try await client.removeFromPlaylist(playlist.id, track: track)
            guard model.session == client.session else { return }
            tracks.removeAll { $0.playlistItemId == track.playlistItemId }
            downloads.updateSavedPlaylist(playlist, items: tracks, client: client)
        } catch { editError = error.localizedDescription }
    }
}

// Draw the background around the same full-width frame that centers the title.
// A plain Text avoids List's adaptive Label layout reserving an invisible icon slot.
struct AlbumActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .center)
            .foregroundStyle(.black)
            .background(Color.mint, in: Capsule())
            .contentShape(Capsule())
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.75 : 1)
    }
}

struct Artwork: View {
    @EnvironmentObject var connection: ConnectionStatus
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var downloads: DownloadStore
    let item: MusicItem
    var cornerRadius: CGFloat = 12
    var imageWidth: Int = 600
    var body: some View {
        GeometryReader { geometry in
            Group {
                if let url = downloads.artworkURL(for: item), let image = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    AsyncImage(url: connection.isOffline ? nil : model.client?.artworkURL(item, maxWidth: imageWidth)) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        ZStack {
                            LinearGradient(colors: [.mint.opacity(0.3), .indigo.opacity(0.3)], startPoint: .topLeading, endPoint: .bottomTrailing)
                            Image(systemName: "music.note").font(geometry.size.width < 40 ? .caption : .largeTitle).foregroundStyle(.mint)
                        }
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        }
    }
}

struct NowPlayingView: View {
    @EnvironmentObject var player: MusicPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var scrub: Double = 0
    @State private var scrubbing = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    if let track = player.current {
                        Artwork(item: track).aspectRatio(1, contentMode: .fit).frame(maxWidth: 340).padding(.top)
                        VStack(spacing: 8) {
                            Text(track.name).font(.title2.bold()).multilineTextAlignment(.center)
                            Text(track.subtitle).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }.frame(maxWidth: .infinity)
                        VStack {
                            Slider(value: Binding(get: { scrubbing ? scrub : min(player.elapsed, max(player.duration, 1)) }, set: { scrub = $0; scrubbing = true }),
                                   in: 0...max(player.duration, 1), onEditingChanged: { editing in
                                if !editing { player.seek(scrub); scrubbing = false }
                            }).accessibilityLabel("Playback position")
                                .disabled(player.duration <= 0)
                                .onChange(of: player.current?.id) { _, _ in scrubbing = false }
                            HStack { Text(clockText(scrubbing ? scrub : player.elapsed)); Spacer(); Text(clockText(player.duration)) }
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 24) {
                            Button { player.previous() } label: {
                                Image(systemName: "backward.end.fill").font(.title)
                                    .frame(width: 56, height: 76)
                                    .contentShape(Rectangle())
                            }.accessibilityLabel("Previous track")
                            Button { player.toggle() } label: {
                                ZStack {
                                    Circle().fill(.mint).frame(width: 76, height: 76)
                                    if player.isBuffering { ProgressView().tint(.black) }
                                    else { Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.largeTitle).foregroundStyle(.black) }
                                }
                            }.accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                            Button { player.next() } label: {
                                Image(systemName: "forward.end.fill").font(.title)
                                    .frame(width: 56, height: 76)
                                    .contentShape(Rectangle())
                            }.disabled(player.index + 1 >= player.queue.count).accessibilityLabel("Next track")
                        }.buttonStyle(.plain)
                            .frame(maxWidth: .infinity, alignment: .center)
                        MixFeedbackButtons()
                        InstantMixButton(item: track).buttonStyle(.bordered)
                        HStack(spacing: 8) {
                            Text("Audio output").foregroundStyle(.secondary)
                            AudioOutputPicker().frame(width: 44, height: 44)
                        }
                        VStack(alignment: .leading, spacing: 14) {
                            Text("UP NEXT").font(.caption.bold()).foregroundStyle(.secondary)
                            ForEach(Array(player.queue.enumerated()).filter { $0.offset > player.index }, id: \.offset) { index, track in
                                Button { player.jump(to: index) } label: {
                                    HStack { Text(track.name); Spacer(); Text(track.subtitle).foregroundStyle(.secondary).lineLimit(1) }
                                        .font(.subheadline).padding(.vertical, 5)
                                }.buttonStyle(.plain)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(26).frame(maxWidth: 520)
                    .frame(maxWidth: .infinity, alignment: .center)
            }.navigationTitle("Now Playing").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var player: MusicPlayer
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var downloads: DownloadStore
    @AppStorage("startup-page") private var startupPage = StartupPage.playlists
    @AppStorage("recommendation-companion-enabled") private var recommendationsEnabled = false
    @AppStorage("recommendation-companion-url") private var recommendationCompanion = ""
    @State private var addingServer = false
    @State private var disconnecting: ServerSession?
    private var sourceArchiveURL: URL? {
        guard let address = Bundle.main.object(forInfoDictionaryKey: "SquovySourceArchiveURL") as? String,
              let url = URL(string: address), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    var body: some View {
        Form {
            Section {
                Picker("Startup page", selection: $startupPage) {
                    ForEach(StartupPage.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.menu)
            } footer: { Text("Applies the next time Squovy launches.") }
            Section {
                ForEach(model.servers, id: \.connectionID) { server in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(server.server.host ?? server.server.absoluteString).font(.headline)
                        Text(server.username).font(.subheadline).foregroundStyle(.secondary)
                        Text(server.server.absoluteString).font(.caption).foregroundStyle(.secondary)
                        Button("Disconnect", role: .destructive) { disconnecting = server }
                    }.padding(.vertical, 4)
                }
                Button { addingServer = true } label: { Label("Add server", systemImage: "plus") }
            } header: { Text("Connected servers") } footer: {
                Text("Music from connected servers appears together. Playlists are edited on their own server.")
            }
            Section {
                Picker("Normalize volume", selection: $player.normalizationMode) {
                    ForEach(VolumeNormalization.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                if let message = player.normalizationMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("Playback") } footer: {
                Text("By song matches loudness between songs. By album preserves volume differences within each album. Uses Jellyfin loudness data; falls back to song data when album data is missing. Songs without data play unchanged.")
            }
            Section {
                Toggle("Child-friendly listening", isOn: $player.childFriendly)
            } footer: {
                Text("Only plays songs with a current child-friendly review on your Jellyfin server. Other songs are skipped, including when offline or using CarPlay. Automated reviews can make mistakes. Review results expire after 30 days.")
            }
            Section {
                Toggle("AudioMuse recommendations", isOn: $recommendationsEnabled)
                    .onChange(of: recommendationsEnabled) { _, _ in model.recommendationsPreferenceChanged() }
                TextField("https://…", text: $recommendationCompanion)
                    .onChange(of: recommendationCompanion) { _, _ in model.recommendationsPreferenceChanged() }
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .accessibilityLabel("Recommendation companion HTTPS address")
            } header: { Text("AudioMuse recommendations") } footer: {
                Text("Optional. Use your own HTTPS companion. It receives your Jellyfin login token to verify your account and sync mix ratings. Turn off to use Jellyfin Instant Mix.")
            }
            Section("Storage") {
                LabeledContent("Saved music", value: ByteCountFormatter.string(fromByteCount: downloads.totalBytes, countStyle: .file))
                DownloadProgressView()
            }
            Section("About") {
                NavigationLink("Privacy") { PrivacyView() }
                if let sourceArchiveURL {
                    Link("Source code (MPL 2.0)", destination: sourceArchiveURL)
                }
                Button("Report a bug") { BugReportPresenter.presentFromPhone() }
            }
        }.navigationTitle("Settings")
            .sheet(isPresented: $addingServer) {
                LoginView().overlay(alignment: .topTrailing) {
                    Button("Cancel") { addingServer = false }.padding()
                }
            }
            .confirmationDialog("Disconnect this server?", isPresented: Binding(get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }), titleVisibility: .visible) {
                if let server = disconnecting {
                    Button("Disconnect", role: .destructive) { model.disconnect(server); disconnecting = nil }
                }
            } message: {
                Text("Its login will be removed and playback will stop. Saved files stay on this device for when you reconnect to the same account.")
            }
    }
}

func clockText(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let value = Int(seconds)
    return "\(value / 60):\(String(format: "%02d", value % 60))"
}
