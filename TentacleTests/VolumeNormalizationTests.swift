import XCTest
import AVFoundation
@testable import Tentacle

final class VolumeNormalizationTests: XCTestCase {
    #if CARPLAY
    @MainActor func testCarPlayUsesThePhonePlayerAndNormalizationSetting() {
        let phone = AppModel.shared.player
        let car = CarPlaySceneDelegate()
        XCTAssertTrue(car.playbackPlayer === phone)
        let original = phone.normalizationMode
        defer { phone.normalizationMode = original }
        phone.normalizationMode = .album
        XCTAssertEqual(car.playbackPlayer.normalizationMode, .album)
        phone.normalizationMode = .track
        XCTAssertEqual(car.playbackPlayer.normalizationMode, .track)
        phone.normalizationMode = .off
        XCTAssertEqual(car.playbackPlayer.normalizationMode, .off)
    }
    #endif
    private func song(track: Double? = nil, album: Double? = nil) throws -> MusicItem {
        var data: [String: Any] = ["Id": "song", "Name": "Song", "Type": "Audio"]
        if let track { data["NormalizationGain"] = track }
        if let album { data["AlbumNormalizationGain"] = album }
        return try JSONDecoder().decode(MusicItem.self, from: JSONSerialization.data(withJSONObject: data))
    }
    func testMetadataRoundTripAndModeSelection() throws {
        let original = try song(track: -8, album: -4)
        let saved = try JSONDecoder().decode(MusicItem.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(VolumeNormalization.track.adjustment(for: saved), -8)
        XCTAssertEqual(VolumeNormalization.album.adjustment(for: saved), -4)
        XCTAssertNil(VolumeNormalization.off.adjustment(for: saved))
        XCTAssertEqual(VolumeNormalization.album.adjustment(for: try song(track: -8)), -8)
        XCTAssertNil(VolumeNormalization.track.adjustment(for: try song()))
        XCTAssertEqual(VolumeNormalization.track.adjustment(for: try song(track: 30)), 12)
        var invalid = original
        invalid.normalizationGain = .nan
        XCTAssertNil(VolumeNormalization.track.adjustment(for: invalid))
        invalid.normalizationGain = 1000
        XCTAssertNil(VolumeNormalization.track.adjustment(for: invalid))
    }
    @MainActor func testSelectionPersistsOnTheDevice() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let player = MusicPlayer(normalizationDefaults: defaults)
        XCTAssertEqual(player.normalizationMode, .off)
        player.normalizationMode = .album
        let reopened = MusicPlayer(normalizationDefaults: defaults)
        XCTAssertEqual(reopened.normalizationMode, .album)
        player.stop()
        reopened.stop()
    }

    func testGainReducesLoudAudioAndRaisesQuietAudio() throws {
        for (sample, db, expected) in [(Float(0.5), -6.020599913, Float(0.25)), (Float(0.05), 12.041199826, Float(0.2))] {
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128)!
            buffer.frameLength = 128
            for channel in 0..<2 { for frame in 0..<128 { buffer.floatChannelData![channel][frame] = sample } }
            let dsp = NormalizationDSP(decibels: db)
            dsp.prepare(format.streamDescription.pointee)
            dsp.process(buffer.mutableAudioBufferList, frames: 128)
            XCTAssertEqual(buffer.floatChannelData![0][100], expected, accuracy: 0.0001)
            XCTAssertEqual(buffer.floatChannelData![1][100], expected, accuracy: 0.0001)
        }
    }
    func testLimiterBoundsBoostedSamplesAndLinksStereoChannels() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128)!
        buffer.frameLength = 128
        for frame in 0..<128 {
            buffer.floatChannelData![0][frame] = 0.9
            buffer.floatChannelData![1][frame] = -0.45
        }
        let dsp = NormalizationDSP(decibels: 12)
        dsp.prepare(format.streamDescription.pointee)
        dsp.process(buffer.mutableAudioBufferList, frames: 128)
        for frame in 0..<128 {
            let left = buffer.floatChannelData![0][frame], right = buffer.floatChannelData![1][frame]
            XCTAssertLessThanOrEqual(abs(left), 0.980001)
            XCTAssertEqual(right, -left / 2, accuracy: 0.000001)
        }
    }
}
