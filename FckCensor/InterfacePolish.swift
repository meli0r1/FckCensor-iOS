import SwiftUI
import UIKit
import ImageIO

@MainActor
enum AppFeedback {
    static func tap() {
        guard UserDefaults.standard.object(forKey: "hapticFeedback") as? Bool ?? true else { return }
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }
    static func success() {
        guard UserDefaults.standard.object(forKey: "hapticFeedback") as? Bool ?? true else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}

struct PlayerPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .animation(.easeOut(duration: 0.13), value: configuration.isPressed)
    }
}

extension View {
    @ViewBuilder
    func playerMorph(_ id: String, in namespace: Namespace.ID, enabled: Bool = true) -> some View {
        if enabled { matchedGeometryEffect(id: id, in: namespace) }
        else { self }
    }
    @ViewBuilder
    func playerClip(_ enabled: Bool) -> some View {
        if enabled { clipped() } else { self }
    }
}

@MainActor
enum ArtworkImages {
    private static let cache = NSCache<NSURL, UIImage>()
    static func cached(_ url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    private static var inflight: [URL: Task<UIImage?, Never>] = [:]
    static func load(_ url: URL) async -> UIImage? {
        if let saved = cached(url) { return saved }
        if let pending = inflight[url] { return await pending.value }
        let pending = Task.detached(priority: .utility) { () -> UIImage? in
            do {
                let data: Data
                if url.isFileURL { data = try Data(contentsOf: url) }
                else {
                    let (bytes, response) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 12))
                    guard (response as? HTTPURLResponse)?.statusCode == 200, bytes.count <= 10 * 1024 * 1024 else { return nil }; data = bytes
                }
                guard data.count <= 10 * 1024 * 1024, let source = CGImageSourceCreateWithData(data as CFData, nil), let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0,
                    [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1000] as CFDictionary) else { return nil }
                return UIImage(cgImage: thumbnail)
            } catch { return nil }
        }
        inflight[url] = pending
        let loaded = await pending.value
        inflight[url] = nil
        if let loaded = loaded {
            cache.countLimit = 60; cache.totalCostLimit = 48 * 1024 * 1024
            let cost = loaded.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            cache.setObject(loaded, forKey: url as NSURL, cost: cost)
        }
        return loaded
    }
}

@MainActor
struct TrackTitleTicker: View {
    let text: String
    let active: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()
    var body: some View {
        let font = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .semibold)
        let width = (text as NSString).size(withAttributes: [.font: font]).width
        GeometryReader { geometry in
            let moving = active && scenePhase == .active && !reduceMotion && width > geometry.size.width + 4
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moving)) { timeline in
                let travel = width + 36
                let cycle = 2 + Double(travel) / 26
                let time = max(0, timeline.date.timeIntervalSince(start)).truncatingRemainder(dividingBy: cycle)
                let offset = moving ? min(travel, CGFloat(max(0, time - 2)) * 26) : 0
                ZStack(alignment: .leading) {
                    Text(text).font(Font(font)).fixedSize().offset(x: -offset)
                    if moving { Text(text).font(Font(font)).fixedSize().offset(x: travel - offset) }
                }.frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading).clipped()
            }
        }.frame(height: font.lineHeight + 2)
            .accessibilityLabel(text)
            .onChange(of: text) { _ in start = Date() }
            .onChange(of: active) { _ in start = Date() }
            .onChange(of: scenePhase) { _ in start = Date() }
    }
}
