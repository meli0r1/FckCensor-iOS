import Foundation

struct PlaybackInterruption {
    private(set) var isInterrupted = false
    private var resumeEntry: UUID?
    mutating func begin(entry: UUID?, intendedToPlay: Bool) {
        guard !isInterrupted else { return }
        isInterrupted = true; resumeEntry = intendedToPlay ? entry : nil
    }
    mutating func requestPlay(entry: UUID?) { if isInterrupted { resumeEntry = entry } }
    mutating func cancelResume() { resumeEntry = nil }
    mutating func end(shouldResume: Bool, selectedEntry: UUID?) -> Bool {
        let resume = isInterrupted && shouldResume && resumeEntry != nil && resumeEntry == selectedEntry
        isInterrupted = false; resumeEntry = nil
        return resume
    }
}
