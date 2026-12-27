import Foundation

struct PlaybackInterruption {
    private(set) var isInterrupted = false
    private var resumeEntry: UUID?
    mutating func begin(entry: UUID?, intendedToPlay: Bool) {
        guard !isInterrupted else { return }
        isInterrupted = true; resumeEntry = intendedToPlay ? entry : nil
    }
    mutating func requestPlay(entry: UUID?, userInitiated: Bool = true) {
        if isInterrupted && userInitiated { resumeEntry = entry }
    }
    mutating func cancelResume() { resumeEntry = nil }
    /// An interruption may never deliver an end notification. An explicit Play
    /// can recover by activating the audio session; call this only after that
    /// activation succeeds. A failed activation must preserve the pending intent.
    mutating func explicitActivationSucceeded() {
        isInterrupted = false; resumeEntry = nil
    }
    mutating func end(shouldResume: Bool, selectedEntry: UUID?) -> Bool {
        let resume = isInterrupted && shouldResume && resumeEntry != nil && resumeEntry == selectedEntry
        isInterrupted = false; resumeEntry = nil
        return resume
    }
}
