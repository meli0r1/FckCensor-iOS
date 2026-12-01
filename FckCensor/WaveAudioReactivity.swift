import SwiftUI
#if canImport(CensorCore)
import CensorCore
#endif

struct WaveVisualFrame: Equatable {
    var energy = 0.0
    var bass = 0.0
    var beat = 0.0
    var phase = 0.0
}

// Only the artwork subscribes to these frames. AudioPlayer and the rest of the
// screen never publish at the animation rate, and the audio callback does no UI work.
@MainActor
private final class WaveAudioReactivity: ObservableObject {
    @Published private(set) var frame = WaveVisualFrame()
    private var generation = UUID()

    func stop() {
        generation = UUID()
        frame = WaveVisualFrame(phase: frame.phase)
    }

    func run(readLevels: @MainActor () -> PlaybackAudioLevels) async {
        let session = UUID()
        generation = session
        var previousTick = ProcessInfo.processInfo.systemUptime
        var lastSequence: UInt32?
        var lastSample = PlaybackAudioLevels.silence
        var lastAudioChange = previousTick
        defer {
            if generation == session { frame = WaveVisualFrame(phase: frame.phase) }
        }
        while !Task.isCancelled && generation == session {
            let now = ProcessInfo.processInfo.systemUptime
            let delta = min(0.08, max(0.001, now - previousTick))
            previousTick = now
            let sample = readLevels()
            // Sequence zero also means the bounded, lock-free read overlapped
            // a writer. Preserve the last coherent snapshot without refreshing
            // its age, instead of treating that retry result as fresh silence.
            if sample.sequence != 0 {
                lastSample = sample
                if sample.sequence != lastSequence {
                    lastSequence = sample.sequence
                    lastAudioChange = now
                }
            }
            // A stalled tap can retain its final sample. Fade it to rest rather
            // than letting a frozen bass hit animate through buffering or silence.
            let fresh = lastSequence != nil && now - lastAudioChange <= 0.25
            var next = frame
            next.energy = approach(frame.energy, target: fresh ? lastSample.energy : 0, delta: delta, release: 0.20)
            next.bass = approach(frame.bass, target: fresh ? lastSample.bass : 0, delta: delta, release: 0.16)
            next.beat = approach(frame.beat, target: fresh ? lastSample.beat : 0, delta: delta, release: 0.10)
            // Phase advances only with measured audio; there is no timer-driven
            // pretend beat, including when a track contains a silent passage.
            next.phase = (frame.phase + delta * (next.energy * 0.9 + next.bass * 0.35 + next.beat * 0.15))
                .truncatingRemainder(dividingBy: .pi * 2)
            if next != frame { frame = next }
            do { try await Task.sleep(nanoseconds: 33_333_333) }
            catch { return }
        }
    }

    private func approach(_ value: Double, target raw: Double, delta: Double, release: Double) -> Double {
        let target = raw.isFinite ? min(1, max(0, raw)) : 0
        let tau = target > value ? 0.025 : release
        let result = value + (target - value) * (1 - exp(-delta / tau))
        return result < 0.0001 ? 0 : min(1, max(0, result))
    }
}

@MainActor
struct WaveReactiveArtwork: View {
    let enabled: Bool
    let viewportHeight: CGFloat
    let readLevels: @MainActor () -> PlaybackAudioLevels
    // Used by the rendering regression tests; ordinary artwork has no observer.
    let onRender: ((WaveVisualFrame) -> Void)?
    @StateObject private var reactivity = WaveAudioReactivity()
    @State private var visible = true

    init(enabled: Bool, viewportHeight: CGFloat,
        readLevels: @escaping @MainActor () -> PlaybackAudioLevels,
        onRender: ((WaveVisualFrame) -> Void)? = nil) {
        self.enabled = enabled
        self.viewportHeight = viewportHeight
        self.readLevels = readLevels
        self.onRender = onRender
    }

    var body: some View {
        let frame = reactivity.frame
        let observer = onRender
        let sampling = enabled && visible
        return Canvas { context, size in
            WaveArtworkRenderer.drawHalo(context: &context, size: size, frame: frame)
            WaveArtworkRenderer.drawWaves(context: &context, size: size, frame: frame)
            observer?(frame)
        }
        .modifier(WaveViewportVisibility(viewportHeight: viewportHeight) { visible = $0 })
        .task(id: sampling) {
            if sampling { await reactivity.run(readLevels: readLevels) }
            else { reactivity.stop() }
        }
    }
}

// Keep drawing math outside the ViewBuilder and give dimensions explicit types.
// This also keeps Swift's Canvas overload inference small on supported Xcodes.
private enum WaveArtworkRenderer {
    static func drawHalo(context: inout GraphicsContext, size: CGSize, frame: WaveVisualFrame) {
        let glow = CGRect(x: size.width * 0.12, y: size.height * 0.10,
            width: size.width * 0.76, height: size.height * 0.74)
        let opacity: Double = 0.08 + frame.bass * 0.10 + frame.beat * 0.10
        let colors: [Color] = [Color.pink.opacity(opacity), Color.purple.opacity(0.03), Color.clear]
        let gradient = Gradient(colors: colors)
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.46)
        let radiusFraction: Double = 0.46 + frame.bass * 0.07 + frame.beat * 0.05
        let radius: CGFloat = size.width * CGFloat(radiusFraction)
        let shading: GraphicsContext.Shading = .radialGradient(gradient, center: center,
            startRadius: 0, endRadius: radius)
        let ellipse = Path(ellipseIn: glow)
        context.drawLayer { halo in
            halo.addFilter(.blur(radius: 28))
            halo.fill(ellipse, with: shading)
        }
    }

    static func drawWaves(context: inout GraphicsContext, size: CGSize, frame: WaveVisualFrame) {
        let colors: [Color] = [Color.purple.opacity(0.35), Color.pink, Color.red, Color.orange.opacity(0.65)]
        let gradient = Gradient(colors: colors)
        let end = CGPoint(x: size.width, y: size.height)
        let shading: GraphicsContext.Shading = .linearGradient(gradient, startPoint: .zero, endPoint: end)
        for line in 0..<7 {
            let path = wavePath(line: line, size: size, frame: frame)
            var opacity: Double = 0.46 + frame.beat * 0.15
            var width: Double = 1.6 + frame.beat * 0.7
            if line == 3 {
                opacity = 0.95 + frame.beat * 0.05
                width = 4.5 + frame.bass * 1.8 + frame.beat * 1.4
            }
            let style = StrokeStyle(lineWidth: CGFloat(width), lineCap: .round, lineJoin: .round)
            var stroke = context
            stroke.opacity = opacity
            stroke.stroke(path, with: shading, style: style)
        }
    }

    private static func wavePath(line: Int, size: CGSize, frame: WaveVisualFrame) -> Path {
        var path = Path()
        let lineIndex = Double(line)
        let baseAmplitude: Double = 32 + lineIndex * 7
        let energyAmplitude: Double = frame.energy * 13 + frame.bass * 15
        let amplitude: Double = baseAmplitude + energyAmplitude + frame.beat * 9
        let baseline: CGFloat = size.height * 0.45
        for step in 0...84 {
            let progress: Double = Double(step) / 84
            let x: CGFloat = size.width * CGFloat(progress)
            let angle: Double = progress * Double.pi * 2 + frame.phase + lineIndex * 0.36
            let detailAngle: Double = progress * Double.pi * 6 - frame.phase * 0.65 + lineIndex * 0.22
            let detail: Double = sin(detailAngle) * frame.energy * 5
            let displacement: Double = sin(angle) * amplitude + detail
            let point = CGPoint(x: x, y: baseline + CGFloat(displacement))
            if step == 0 { path.move(to: point) }
            else { path.addLine(to: point) }
        }
        return path
    }
}
