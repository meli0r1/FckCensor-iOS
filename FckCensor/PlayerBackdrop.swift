import SwiftUI
import UIKit
import ImageIO

struct PlayerPalette: Hashable {
    let hue: Double
    let saturation: Double
    let secondaryHue: Double
    static let fallback = PlayerPalette(hue: 0.98, saturation: 0.78, secondaryHue: 0.77)
    var primary: Color { Color(hue: hue, saturation: saturation, brightness: 0.65) }
    var secondary: Color { Color(hue: secondaryHue, saturation: saturation * 0.85, brightness: 0.48) }
    var accent: Color { Color(hue: hue, saturation: saturation * 0.65, brightness: 1) }
}

@MainActor
enum PlayerPaletteLoader {
    private final class Box: NSObject { let palette: PlayerPalette; init(_ palette: PlayerPalette) { self.palette = palette; super.init() } }
    private static let cache = NSCache<NSURL, Box>()
    static func load(_ url: URL?) async -> PlayerPalette {
        guard let url = url else { return .fallback }
        if let saved = cache.object(forKey: url as NSURL) { return saved.palette }
        do {
            let data: Data
            if url.isFileURL { data = try Data(contentsOf: url) }
            else {
                let (bytes, response) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10))
                guard (response as? HTTPURLResponse)?.statusCode == 200, bytes.count <= 10 * 1024 * 1024 else { return .fallback }
                data = bytes
            }
            guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 48] as CFDictionary) else { return .fallback }
            let palette = colors(thumbnail)
            cache.countLimit = 24; cache.setObject(Box(palette), forKey: url as NSURL)
            return palette
        } catch { return .fallback }
    }
    private static func colors(_ image: CGImage) -> PlayerPalette {
        let width = 24, height = 24
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))); return true
        }
        guard drawn else { return .fallback }
        var buckets: [Int: (r: Double, g: Double, b: Double, weight: Double)] = [:]
        for index in stride(from: 0, to: pixels.count, by: 4) where pixels[index + 3] > 220 {
            let r = Double(pixels[index]) / 255, g = Double(pixels[index + 1]) / 255, b = Double(pixels[index + 2]) / 255
            let maximum = max(r, max(g, b)), minimum = min(r, min(g, b))
            guard maximum > 0.12, maximum - minimum > 0.08 else { continue }
            let key = Int(r * 7) << 6 | Int(g * 7) << 3 | Int(b * 7)
            let weight = 0.4 + (maximum - minimum) / maximum
            let old = buckets[key] ?? (0, 0, 0, 0)
            buckets[key] = (old.r + r * weight, old.g + g * weight, old.b + b * weight, old.weight + weight)
        }
        let ranked = buckets.values.sorted { $0.weight > $1.weight }
        guard let first = ranked.first else { return .fallback }
        func hue(_ value: (r: Double, g: Double, b: Double, weight: Double)) -> (Double, Double) {
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
            UIColor(red: CGFloat(value.r / value.weight), green: CGFloat(value.g / value.weight), blue: CGFloat(value.b / value.weight), alpha: 1)
                .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
            return (Double(hue), Double(saturation))
        }
        let primary = hue(first)
        let secondary = ranked.dropFirst().prefix(12).map(hue).first { candidate in
            let difference = abs(candidate.0 - primary.0); return min(difference, 1 - difference) > 0.12
        }?.0 ?? (primary.0 + 0.13).truncatingRemainder(dividingBy: 1)
        return PlayerPalette(hue: primary.0, saturation: max(0.45, min(0.88, primary.1)), secondaryHue: secondary)
    }
}

struct PlayerBackdrop: View {
    let palette: PlayerPalette
    let animated: Bool
    var body: some View {
        ZStack {
            Color.black
            TimelineView(.animation(minimumInterval: 1.0 / 12, paused: !animated)) { timeline in
                Canvas { context, size in
                    let time = timeline.date.timeIntervalSinceReferenceDate * 0.12
                    context.addFilter(.blur(radius: min(size.width, size.height) * 0.19))
                    let diameter = size.width * 1.35
                    let first = CGRect(x: -size.width * 0.35 + CGFloat(sin(time)) * 35,
                        y: -size.height * 0.14 + CGFloat(cos(time)) * 45, width: diameter, height: diameter)
                    let second = CGRect(x: size.width * 0.1 + CGFloat(cos(time * 0.8)) * 40,
                        y: size.height * 0.2 + CGFloat(sin(time * 0.7)) * 55, width: diameter, height: diameter)
                    context.fill(Path(ellipseIn: first), with: .color(palette.primary.opacity(0.9)))
                    context.fill(Path(ellipseIn: second), with: .color(palette.secondary.opacity(0.8)))
                }
            }.id(palette).transition(.opacity)
            LinearGradient(colors: [.black.opacity(0.12), .black.opacity(0.38), .black.opacity(0.88)], startPoint: .top, endPoint: .bottom)
        }.ignoresSafeArea()
    }
}
