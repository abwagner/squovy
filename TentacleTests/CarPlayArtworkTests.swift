import XCTest
import UIKit
@testable import Tentacle

final class CarPlayArtworkTests: XCTestCase {
    private var directory: URL!
    private var transport: URLSession!
    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProtocol.self]
        transport = URLSession(configuration: config)
    }
    override func tearDown() {
        transport.invalidateAndCancel()
        MockProtocol.handler = nil
        try? FileManager.default.removeItem(at: directory)
    }
    private func picture(_ color: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 800, height: 400), format: format).pngData { context in
            color.setFill(); context.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
        }
    }
    func testConcurrentRowsShareRequestAndDiskCacheSurvivesNewStore() async throws {
        let bytes = picture(.red)
        var requests = 0
        MockProtocol.handler = { _ in requests += 1; return (200, bytes) }
        let url = URL(string: "https://music.example.test/cover?ApiKey=private-credential&tag=one")!
        let store = CarPlayArtworkStore(directory: directory, transport: transport)
        let images = await withTaskGroup(of: UIImage?.self) { group in
            for _ in 0..<12 { group.addTask { await store.image(at: url) } }
            var images: [UIImage] = []
            for await image in group { if let image { images.append(image) } }
            return images
        }
        XCTAssertEqual(images.count, 12)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(images.first?.cgImage?.width, 160)
        XCTAssertEqual(images.first?.cgImage?.height, 160)
        let nextScene = CarPlayArtworkStore(directory: directory, transport: transport)
        let restored = await nextScene.image(at: url)
        XCTAssertNotNil(restored)
        XCTAssertEqual(requests, 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(names.allSatisfy { $0.count == 68 && !$0.contains("private-credential") })
        let otherAccount = URL(string: "https://music.example.test/cover?ApiKey=other-account&tag=one")!
        _ = await nextScene.image(at: otherAccount)
        XCTAssertEqual(requests, 2, "Cached artwork must not cross account/token namespaces")
    }
    func testMissingArtworkIsNotRetriedForEverySongAndInvalidDataIsNotCached() async throws {
        var requests = 0
        MockProtocol.handler = { _ in requests += 1; return (200, Data("not an image".utf8)) }
        let store = CarPlayArtworkStore(directory: directory, transport: transport)
        let url = URL(string: "https://music.example.test/missing")!
        for _ in 0..<5 { let image = await store.image(at: url); XCTAssertNil(image) }
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let insecure = await store.image(at: URL(string: "http://music.example.test/cover")!)
        XCTAssertNil(insecure)
        XCTAssertEqual(requests, 1)
    }
    func testChangedLocalCoverInvalidatesThumbnailWithoutNetwork() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("source.jpg")
        try picture(.red).write(to: file)
        MockProtocol.handler = { _ in XCTFail("Local artwork must not use the network"); return (500, Data()) }
        let store = CarPlayArtworkStore(directory: directory.appendingPathComponent("thumbnails"), transport: transport)
        let first = await store.image(at: file)
        try picture(.blue).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: file.path)
        let changed = await store.image(at: file)
        XCTAssertNotNil(first)
        XCTAssertNotNil(changed)
        XCTAssertNotEqual(first?.pngData(), changed?.pngData())
    }
    func testDiskBudgetEvictsThumbnailsWithoutDeletingSavedMusic() async throws {
        let bytes = picture(.red)
        MockProtocol.handler = { _ in (200, bytes) }
        let store = CarPlayArtworkStore(directory: directory, transport: transport, maxBytes: 1)
        let image = await store.image(at: URL(string: "https://music.example.test/cover")!)
        XCTAssertNotNil(image)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}
