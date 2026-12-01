import SwiftUI

// A returning view can keep exactly the same geometry. Publish on every appearance
// as well as geometry changes instead of depending on PreferenceKey changes alone.
@MainActor
struct WaveViewportVisibility: ViewModifier {
    let viewportHeight: CGFloat
    let changed: (Bool) -> Void
    @State private var latestFrame: CGRect?
    @State private var appeared = false

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { geometry in
                    let frame = geometry.frame(in: .named("mainScrollViewport"))
                    Color.clear
                        .onAppear { update(frame) }
                        .onChange(of: frame) { update($0) }
                }
            }
            .onAppear {
                appeared = true
                changed(Self.intersectsViewport(latestFrame, height: viewportHeight))
            }
            .onChange(of: viewportHeight) { height in
                if appeared { changed(Self.intersectsViewport(latestFrame, height: height)) }
            }
            .onDisappear {
                appeared = false
                changed(false)
            }
    }

    private func update(_ frame: CGRect) {
        latestFrame = frame
        if appeared { changed(Self.intersectsViewport(frame, height: viewportHeight)) }
    }

    static func intersectsViewport(_ frame: CGRect?, height: CGFloat) -> Bool {
        // Layout is not settled on the first appearance. Allow the cheap sampler
        // to start until a real frame arrives; zero layout must never latch it off.
        guard let frame = frame, frame.width > 0, frame.height > 0, height > 0 else { return true }
        return frame.maxY > 0 && frame.minY < height
    }
}
