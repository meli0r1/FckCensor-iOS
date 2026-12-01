import SwiftUI

private struct WaveVisualFrame: Equatable {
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

    func run(player: AudioPlayer) async {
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
            let sample = player.audioReactiveLevels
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
    let player: AudioPlayer
    let enabled: Bool
    @StateObject private var reactivity = WaveAudioReactivity()

    var body: some View {
        Canvas { context, size in
            let frame = reactivity.frame
            let energy = frame.energy
            let bass = frame.bass
            let beat = frame.beat
            let glow = CGRect(x: size.width * 0.12, y: size.height * 0.10,
                width: size.width * 0.76, height: size.height * 0.74)
            context.drawLayer { halo in
                halo.addFilter(.blur(radius: 28))
                halo.fill(Path(ellipseIn: glow), with: .radialGradient(
                    Gradient(colors: [.pink.opacity(0.08 + bass * 0.10 + beat * 0.10), .purple.opacity(0.03), .clear]),
                    center: CGPoint(x: size.width * 0.5, y: size.height * 0.46),
                    startRadius: 0, endRadius: size.width * CGFloat(0.46 + bass * 0.07 + beat * 0.05)))
            }
            let colors = Gradient(colors: [.purple.opacity(0.35), .pink, .red, .orange.opacity(0.65)])
            for line in 0..<7 {
                var path = Path()
                let amplitude = 32 + Double(line) * 7 + energy * 13 + bass * 15 + beat * 9
                for step in 0...84 {
                    let progress = Double(step) / 84
                    let x = size.width * CGFloat(progress)
                    let angle = progress * .pi * 2 + frame.phase + Double(line) * 0.36
                    let detail = sin(progress * .pi * 6 - frame.phase * 0.65 + Double(line) * 0.22) * energy * 5
                    let y = size.height * 0.45 + CGFloat(sin(angle) * amplitude + detail)
                    if step == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                var stroke = context
                stroke.opacity = (line == 3 ? 0.95 : 0.46) + beat * (line == 3 ? 0.05 : 0.15)
                stroke.stroke(path, with: .linearGradient(colors, startPoint: .zero,
                    endPoint: CGPoint(x: size.width, y: size.height)),
                    style: StrokeStyle(lineWidth: CGFloat(line == 3 ? 4.5 + bass * 1.8 + beat * 1.4 : 1.6 + beat * 0.7),
                        lineCap: .round, lineJoin: .round))
            }
        }
        .task(id: enabled) {
            if enabled { await reactivity.run(player: player) }
            else { reactivity.stop() }
        }
    }
}
