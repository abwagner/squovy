import Foundation
import ImageIO
import UIKit

/// Image reads, decoding, cropping and disk writes run on this actor, never MainActor.
/// The shared store outlives a CarPlay scene and coalesces album-cover requests.
actor CarPlayArtworkStore {
    static let shared = CarPlayArtworkStore()
    static let pixelSize = 160
    private let directory: URL
    private let transport: URLSession
    private let maxBytes: Int
    private let maxAge: TimeInterval
    private let memory = NSCache<NSString, UIImage>()
    private var pending: [String: Task<UIImage?, Never>] = [:]
    private var failures: [String: Date] = [:]

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CarPlayArtwork-v1", isDirectory: true),
         transport: URLSession = CarPlayArtworkStore.transport,
         maxBytes: Int = 24 * 1024 * 1024, maxAge: TimeInterval = 14 * 86400) {
        self.directory = directory
        self.transport = transport
        self.maxBytes = maxBytes
        self.maxAge = maxAge
        memory.totalCostLimit = 8 * 1024 * 1024
    }

    private static let transport: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 2
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        config.urlCache = nil
        return URLSession(configuration: config, delegate: SameOriginRedirects(), delegateQueue: nil)
    }()

    func image(at url: URL) async -> UIImage? {
        guard !Task.isCancelled, url.isFileURL || url.scheme?.lowercased() == "https" else { return nil }
        // Include account/token/image-tag identity, but never persist a URL or credential.
        var identity = url.absoluteString
        if url.isFileURL {
            // URL resource values may be cached on a reused URL instance.
            guard let values = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            identity += "|\((values[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\((values[.size] as? NSNumber)?.intValue ?? 0)"
        }
        let key = AccountIdentity.digest(identity)
        if let image = memory.object(forKey: key as NSString) { return image }
        if let task = pending[key] { return await task.value }
        if let until = failures[key], until > Date() { return nil }
        // A cancelled list stops requesting new images; shared work already in progress
        // may finish for other lists and populate the cache within the short timeout.
        let task = Task { await self.load(url, key: key) }
        pending[key] = task
        let image = await task.value
        pending[key] = nil
        if let image {
            memory.setObject(image, forKey: key as NSString, cost: Self.pixelSize * Self.pixelSize * 4)
            failures[key] = nil
        } else {
            if failures.count >= 256 { failures.removeAll() }
            failures[key] = Date().addingTimeInterval(30)
        }
        return image
    }

    private func load(_ url: URL, key: String) async -> UIImage? {
        let file = directory.appendingPathComponent(key + ".png")
        if let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
           let date = values.contentModificationDate, Date().timeIntervalSince(date) < maxAge,
           let data = try? Data(contentsOf: file), let image = Self.thumbnail(data) {
            return image
        }
        let data: Data
        if url.isFileURL {
            guard let bytes = try? Data(contentsOf: url) else { return nil }
            data = bytes
        } else {
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (bytes, response) = try? await transport.data(for: request),
                  let response = response as? HTTPURLResponse, response.statusCode == 200 else { return nil }
            data = bytes
        }
        guard data.count <= 12 * 1024 * 1024, let image = Self.thumbnail(data) else { return nil }
        if let png = image.pngData() {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? png.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            prune()
        }
        return image
    }

    private static func thumbnail(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: pixelSize
              ] as CFDictionary),
              let context = CGContext(data: nil, width: pixelSize, height: pixelSize, bitsPerComponent: 8,
                bytesPerRow: pixelSize * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let side = CGFloat(pixelSize)
        let scale = max(side / CGFloat(image.width), side / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2,
                                      width: size.width, height: size.height))
        guard let result = context.makeImage() else { return nil }
        return UIImage(cgImage: result, scale: 2, orientation: .up)
    }

    private func prune() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        var entries: [(URL, Int, Date)] = []
        for file in files where file.pathExtension == "png" {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let date = values.contentModificationDate else { continue }
            if Date().timeIntervalSince(date) >= maxAge { try? FileManager.default.removeItem(at: file) }
            else { entries.append((file, values.fileSize ?? 0, date)) }
        }
        var bytes = entries.reduce(0) { $0 + $1.1 }
        for (file, size, _) in entries.sorted(by: { $0.2 < $1.2 }) where bytes > maxBytes {
            if (try? FileManager.default.removeItem(at: file)) != nil { bytes -= size }
        }
    }
}
