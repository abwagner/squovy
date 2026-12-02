# Squovy

A free, native iPhone music player for Jellyfin.

**Requirements:** A Jellyfin account on a server you can reach over HTTPS. You or someone else can host it. For optional AudioMuse mixes, the server admin runs AudioMuse-AI and configures its Jellyfin plugin. Squovy connects to Jellyfin using your server URL.

## Features

### Library and playlists

- Sign in with your Jellyfin account or Quick Connect.
- Browse and search playlists, albums, and artists across connected Jellyfin servers.
- Create and edit playlists with flexible sorting and multi-song selection.

### Playback and offline listening

- Shuffle by song or album.
- Normalize song or album loudness using Jellyfin metadata.
- Save playlists, albums, artists, and songs for offline listening.
- Download in the background and automatically fetch new songs in saved collections.
- Enable child-friendly listening to skip songs without a current review, including offline and in CarPlay.

### Instant Mix

- Start a Jellyfin Instant Mix from a song, album, artist, or playlist.
- Get acoustic matches when your Jellyfin server uses the AudioMuse-AI plugin.

### CarPlay

- Browse playlists, albums, and artists with artwork.
- Play or shuffle a collection and control playback from Now Playing.
- Browse and play saved music when Jellyfin is out of reach.

### iPhone controls

- Control background playback from the Lock Screen or send audio to AirPlay.
- Use Shortcuts to open Squovy or play a playlist with optional shuffle.
- Choose your startup page.
- Shake your iPhone to draft a bug report.

## iPhone examples

<p align="center">
  <img src="Design/screenshots/public/iphone-playlists.png" width="30%" alt="Playlists with search and the New Playlist button" />
  <img src="Design/screenshots/public/iphone-playlist.png" width="30%" alt="A playlist with song and album shuffle controls" />
  <img src="Design/screenshots/app-store/04-now-playing.png" width="30%" alt="Now Playing with album artwork and playback controls" />
</p>

## CarPlay examples

<p align="center">
  <img src="Design/screenshots/public/carplay-playlists.png" width="48%" alt="CarPlay playlists with cover art" />
  <img src="Design/screenshots/public/carplay-albums.png" width="48%" alt="CarPlay albums with cover art and artist names" />
  <img src="Design/screenshots/public/carplay-artists.png" width="48%" alt="CarPlay artists with artist artwork" />
  <img src="Design/screenshots/public/carplay-now-playing.png" width="48%" alt="CarPlay Now Playing with track details and playback controls" />
</p>

The examples use a fictional library. [Image credits](Design/screenshots/public/README.md)

## License

Squovy’s original source code is available under the [Mozilla Public License 2.0](LICENSE). Third-party materials retain their existing terms.
