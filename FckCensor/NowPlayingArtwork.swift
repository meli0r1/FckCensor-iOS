import UIKit
import ImageIO
import MediaPlayer

@MainActor
enum NowPlayingArtwork {
    private static let cache = NSCache<NSURL, UIImage>()

    static func load(_ url: URL?) async -> MPMediaItemArtwork? {
        guard let url = url else { return nil }
        var candidates: [URL] = []
        // Yandex's size token is already substituted in catalog/collection metadata.
        if url.host?.hasSuffix("yandex.net") == true || url.host?.hasSuffix("yandex.ru") == true {
            if let large = URL(string: url.absoluteString.replacingOccurrences(of: "/400x400", with: "/1000x1000")) { candidates.append(large) }
        }
        if !candidates.contains(url) { candidates.append(url) }
        for candidate in candidates {
            if Task.isCancelled { return nil }
            if let cached = cache.object(forKey: candidate as NSURL) { return artwork(cached) }
            do {
                let request = URLRequest(url: candidate, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 12)
                let data: Data
                if candidate.isFileURL { data = try Data(contentsOf: candidate) }
                else {
                    let result = try await URLSession.shared.data(for: request)
                    guard (result.1 as? HTTPURLResponse)?.statusCode == 200 else { continue }; data = result.0
                }
                guard !Task.isCancelled,
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1000
                      ] as CFDictionary) else { continue }
                let image = UIImage(cgImage: thumbnail)
                cache.countLimit = 12
                cache.setObject(image, forKey: candidate as NSURL)
                return artwork(image)
            } catch { continue }
        }
        return nil
    }

    private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        // The image is immutable and already downsampled; the system scales it for its surfaces.
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
