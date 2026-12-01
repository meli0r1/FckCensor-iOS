#if canImport(AppKit)
import AppKit
import SwiftUI
import XCTest
import CensorCore
@testable import CensorVisuals

private final class WaveRenderProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var phase = 0.0
    private var energy = 0.0
    private var beat = 0.0

    func record(_ frame: WaveVisualFrame) {
        lock.lock()
        count += 1
        phase = max(phase, frame.phase)
        energy = max(energy, frame.energy)
        beat = max(beat, frame.beat)
        lock.unlock()
    }

    var snapshot: (count: Int, phase: Double, energy: Double, beat: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (count, phase, energy, beat)
    }
}

@MainActor
private final class WaveHarnessModel: ObservableObject {
    @Published var enabled = true
    @Published var offset: CGFloat = 0
    @Published var path: [Int] = []
    private(set) var reads = 0
    let probe = WaveRenderProbe()

    func nextLevels() -> PlaybackAudioLevels {
        reads += 1
        let beat = reads % 12 < 3 ? 0.95 : 0.08
        return PlaybackAudioLevels(energy: 0.7, bass: 0.8, beat: beat,
            sequence: UInt32(truncatingIfNeeded: reads))
    }
}

@MainActor
private struct WaveTestHarness: View {
    @ObservedObject var model: WaveHarnessModel

    var body: some View {
        let probe = model.probe
        return NavigationStack(path: $model.path) {
            ZStack(alignment: .top) {
                Color.black
                WaveReactiveArtwork(enabled: model.enabled, viewportHeight: 330,
                    readLevels: { model.nextLevels() }, onRender: { probe.record($0) })
                    .frame(width: 390, height: 290).offset(y: model.offset)
            }
            .frame(width: 390, height: 330)
            .coordinateSpace(name: "mainScrollViewport")
            .navigationDestination(for: Int.self) { _ in Text("Another screen") }
        }
        .frame(width: 390, height: 330)
    }
}

@MainActor
private final class WaveTestWindow {
    let window: NSWindow
    let host: NSHostingView<WaveTestHarness>

    init(model: WaveHarnessModel) {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 330),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: WaveTestHarness(model: model))
        window.contentView = host
        window.orderFront(nil)
        draw()
    }

    func draw() {
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
    }

    func close() { window.close() }
}

@MainActor
final class WaveArtworkTests: XCTestCase {
    func testPublishedAudioLevelsReachRealCanvasRendering() async throws {
        let model = WaveHarnessModel()
        let surface = WaveTestWindow(model: model)
        defer { surface.close() }
        let animated = await waitFor(surface) {
            let rendered = model.probe.snapshot
            return model.reads >= 4 && rendered.count > 1 && rendered.phase > 0 && rendered.energy > 0.1 && rendered.beat > 0.1
        }
        XCTAssertTrue(animated, "A mounted production Canvas must render the frames published by its sampler")
    }

    func testPlaybackAndViewportGatesStopAndRestartSampling() async throws {
        let model = WaveHarnessModel()
        let surface = WaveTestWindow(model: model)
        defer { surface.close() }
        let started = await waitFor(surface) { model.reads >= 3 }
        XCTAssertTrue(started)

        model.enabled = false
        let paused = await stableReadCount(model, surface: surface)
        XCTAssertNotNil(paused, "Disabling playback must cancel sampling")
        let beforeResume = model.reads
        model.enabled = true
        let resumed = await waitFor(surface) { model.reads >= beforeResume + 3 }
        XCTAssertTrue(resumed)

        model.offset = -600
        let offscreen = await stableReadCount(model, surface: surface)
        XCTAssertNotNil(offscreen, "An artwork above the viewport must stop sampling")
        let beforeReturn = model.reads
        model.offset = 0
        let returned = await waitFor(surface) { model.reads >= beforeReturn + 3 }
        XCTAssertTrue(returned, "Returning to the original viewport must restart sampling")
    }

    func testNavigationReturnWithSameGeometryKeepsArtworkResponsive() async throws {
        let model = WaveHarnessModel()
        let surface = WaveTestWindow(model: model)
        defer { surface.close() }
        let started = await waitFor(surface) { model.reads >= 3 }
        XCTAssertTrue(started)
        let originalBounds = surface.host.bounds
        model.path = [1]
        // NavigationStack may retain an appeared root behind the destination on
        // macOS. Exercise the round trip without assuming a disappearance event.
        try await Task.sleep(nanoseconds: 250_000_000)
        surface.draw()
        let beforeReturn = model.reads
        let beforeRender = model.probe.snapshot
        model.path = []
        let returned = await waitFor(surface) {
            let rendered = model.probe.snapshot
            return model.reads >= beforeReturn + 3 && rendered.count > beforeRender.count && rendered.phase > beforeRender.phase
        }
        XCTAssertTrue(returned, "Returning at the same size must produce fresh samples and newly drawn audio frames")
        XCTAssertEqual(surface.host.bounds, originalBounds)
    }

    func testUnknownFirstLayoutIsEligibleUntilRealBoundsArrive() {
        XCTAssertTrue(WaveViewportVisibility.intersectsViewport(nil, height: 330))
        XCTAssertTrue(WaveViewportVisibility.intersectsViewport(.zero, height: 330))
        XCTAssertTrue(WaveViewportVisibility.intersectsViewport(CGRect(x: 0, y: 10, width: 390, height: 290), height: 330))
        XCTAssertFalse(WaveViewportVisibility.intersectsViewport(CGRect(x: 0, y: -600, width: 390, height: 290), height: 330))
        XCTAssertFalse(WaveViewportVisibility.intersectsViewport(CGRect(x: 0, y: 600, width: 390, height: 290), height: 330))
    }

    private func waitFor(_ surface: WaveTestWindow, condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        repeat {
            surface.draw()
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return condition()
    }

    private func stableReadCount(_ model: WaveHarnessModel, surface: WaveTestWindow) async -> Int? {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        var previous = model.reads
        var unchangedSince = ProcessInfo.processInfo.systemUptime
        repeat {
            surface.draw()
            let now = ProcessInfo.processInfo.systemUptime
            if model.reads != previous {
                previous = model.reads
                unchangedSince = now
            }
            if now - unchangedSince >= 0.18 { return previous }
            try? await Task.sleep(nanoseconds: 20_000_000)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return nil
    }
}
#endif
