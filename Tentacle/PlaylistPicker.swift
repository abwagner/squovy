import SwiftUI

struct NewPlaylistView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var connection: ConnectionStatus
    @Environment(\.dismiss) private var dismiss
    let onCreated: () -> Void
    @State private var name = ""
    @State private var serverKey = ""
    @State private var saving = false
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    private var availableServers: [ServerSession] {
        model.servers.filter { !connection.unavailableServers.contains($0.connectionID) }
    }

    private var serverIsReachable: Bool {
        !connection.isOffline && availableServers.contains { $0.connectionID == serverKey }
    }

    private var canCreate: Bool {
        !saving && serverIsReachable && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Playlist name", text: $name)
                    .focused($nameFocused)
                    .submitLabel(.done)
                    .onSubmit(save)
                    .disabled(saving)
                if model.servers.count > 1 {
                    Picker("Jellyfin server", selection: $serverKey) {
                        ForEach(model.servers, id: \.connectionID) { server in
                            Text("\(server.username) · \(server.server.absoluteString)")
                                .tag(server.connectionID)
                        }
                    }
                    .disabled(saving)
                }
                if !serverIsReachable {
                    Text("Connect to the selected Jellyfin server to create this playlist.").foregroundStyle(.secondary)
                }
                if saving { ProgressView("Creating playlist…") }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("New Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: save).disabled(!canCreate)
                }
            }
            .onAppear {
                serverKey = availableServers.first?.connectionID ?? model.servers.first?.connectionID ?? ""
                nameFocused = true
            }
            .interactiveDismissDisabled(saving)
        }
    }

    private func save() {
        guard canCreate, let client = model.client else { return }
        let destination = serverKey
        let title = name
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                _ = try await client.createEmptyPlaylist(named: title, serverKey: destination)
                dismiss()
                onCreated()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct PlaylistAddition: Identifiable {
    let id = UUID()
    let tracks: [MusicItem]
}

struct PlaylistPicker: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var downloads: DownloadStore
    @EnvironmentObject var connection: ConnectionStatus
    @Environment(\.dismiss) private var dismiss
    let tracks: [MusicItem]
    let onAdded: (String) -> Void
    @State private var playlists: [MusicItem] = []
    @State private var search = ""
    @State private var loading = true
    @State private var addingID: String?
    @State private var error: String?
    @State private var loadedSession: ServerSession?
    @State private var namingPlaylist = false
    @State private var playlistName = ""
    @State private var creatingPlaylist = false
    private var isSaving: Bool { addingID != nil || creatingPlaylist }
    private var isSingleServerSelection: Bool { !tracks.isEmpty && Set(tracks.map(\.serverKey)).count == 1 }
    private var trimmedName: String { playlistName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var matches: [MusicItem] {
        playlists.filter { search.isEmpty || $0.name.localizedStandardContains(search) }
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(tracks.count == 1 ? "Choose a playlist for \(tracks[0].name)." : "Choose a playlist for \(tracks.count) songs.")
                        .foregroundStyle(.secondary)
                }
                if connection.isOffline {
                    Text("Connect to Jellyfin to add songs to a playlist.").foregroundStyle(.secondary)
                } else if loading {
                    ProgressView("Loading playlists…")
                } else {
                    if isSingleServerSelection {
                        Button {
                            playlistName = ""
                            namingPlaylist = true
                        } label: {
                            Label("New Playlist", systemImage: "plus")
                        }.disabled(isSaving)
                    } else {
                        Text("Select songs from one Jellyfin server to add them to a playlist.").foregroundStyle(.secondary)
                    }
                    if creatingPlaylist { ProgressView("Creating playlist…") }
                    if let error {
                        Text(error).foregroundStyle(.red)
                        if loadedSession == nil { Button("Retry") { Task { await load() } } }
                    }
                    if playlists.isEmpty && error == nil && isSingleServerSelection {
                        Text("No existing playlists on this server.").foregroundStyle(.secondary)
                    } else if matches.isEmpty && !search.isEmpty {
                        ContentUnavailableView.search(text: search)
                    }
                    ForEach(matches) { playlist in
                        Button { Task { await add(to: playlist) } } label: {
                            HStack {
                                Label(playlist.name, systemImage: "music.note.list")
                                Spacer()
                                if addingID == playlist.id { ProgressView() }
                                else { Image(systemName: "plus") }
                            }.frame(minHeight: 36)
                        }.disabled(isSaving || loadedSession != model.session)
                    }
                }
            }
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search playlists")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(isSaving) } }
            .alert("New Playlist", isPresented: $namingPlaylist) {
                TextField("Playlist name", text: $playlistName)
                Button("Cancel", role: .cancel) { }
                Button("Create") { Task { await createPlaylist() } }.disabled(trimmedName.isEmpty)
            }
            .interactiveDismissDisabled(isSaving)
            .task(id: connection.isOffline) { await load() }
            .refreshable { await load() }
        }
    }

    private func load() async {
        guard !isSaving else { return }
        loading = true
        loadedSession = nil
        error = nil
        defer { loading = false }
        guard !connection.isOffline, let client = model.client else { return }
        do {
            let items = try await client.allPlaylists()
            guard model.session == client.session, !Task.isCancelled else { return }
            // Jellyfin cannot reference tracks hosted by another independent server.
            let sources = Set(tracks.compactMap(\.serverKey))
            playlists = client.isCombinedLibrary ? items.filter { playlist in
                guard let key = playlist.serverKey else { return false }
                return sources.count == 1 && sources.contains(key)
            } : items
            loadedSession = client.session
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func add(to playlist: MusicItem) async {
        guard !isSaving, !connection.isOffline, let client = model.client,
              client.session == loadedSession else { return }
        addingID = playlist.id
        error = nil
        defer { addingID = nil }
        do {
            try await client.addToPlaylist(playlist.id, tracks: tracks)
            guard model.session == client.session else { dismiss(); return }
            // Do not repeat the POST if refreshing the saved copy fails: that would add duplicates.
            if downloads.collections.contains(where: { $0.id == playlist.id }) {
                do {
                    let updated = try await client.tracks(in: playlist)
                    guard model.session == client.session else { dismiss(); return }
                    downloads.updateSavedPlaylist(playlist, items: updated, client: client)
                } catch {
                    downloads.error = "Songs were added to Jellyfin, but the offline playlist could not be refreshed. Squovy will retry automatically when connected."
                }
            }
            dismiss()
            onAdded(playlist.name)
        } catch { self.error = error.localizedDescription }
    }

    private func createPlaylist() async {
        let name = trimmedName
        guard !isSaving, !loading, isSingleServerSelection, !name.isEmpty,
              !connection.isOffline, let client = model.client else { return }
        creatingPlaylist = true
        error = nil
        defer { creatingPlaylist = false }
        do {
            _ = try await client.createPlaylist(named: name, tracks: tracks)
            dismiss()
            if model.session == client.session { onAdded(name) }
        } catch { self.error = error.localizedDescription }
    }
}
