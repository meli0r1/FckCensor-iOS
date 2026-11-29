import Foundation
import Combine
import Network

@MainActor
final class AudioPreferences: ObservableObject {
    @Published var streaming = AudioQualityMode(rawValue: UserDefaults.standard.string(forKey: "streamingQuality") ?? "") ?? .automatic {
        didSet { UserDefaults.standard.set(streaming.rawValue, forKey: "streamingQuality") }
    }
    @Published var downloads = AudioQualityMode(rawValue: UserDefaults.standard.string(forKey: "downloadQuality") ?? "") ?? .high {
        didSet { UserDefaults.standard.set(downloads.rawValue, forKey: "downloadQuality") }
    }
    @Published private(set) var connection = QualityConnection()
    var effectiveStreaming: ResolvedAudioQuality { streaming.resolved(on: connection) }
    private let monitor = NWPathMonitor()
    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let state = QualityConnection(known: true, connected: path.status == .satisfied,
                unmetered: path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet),
                expensive: path.isExpensive, constrained: path.isConstrained)
            Task { @MainActor [weak self] in self?.connection = state }
        }
        monitor.start(queue: DispatchQueue(label: "FckCensor.QualityNetwork"))
    }
}
