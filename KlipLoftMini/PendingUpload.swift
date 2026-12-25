import Foundation

/// The changes made on this Mac that iCloud doesn't have yet, by time: Apple's sync engine doesn't
/// say what it still has to send. macOS decides when an upload runs, has held one back for hours,
/// and gives apps no public call to ask for it. So KlipLoft Mini notes each change, doesn't call the Mac
/// up to date until an upload has sent it, and offers a restart, which starts one, after a while.
struct PendingUpload: Equatable {
    /// Waiting this long with the Mac awake and online, only a restart is likely to help.
    static let stuckAfter: TimeInterval = 10 * 60

    /// The oldest and the newest change still waiting; nil when everything was uploaded.
    private(set) var since: Date?
    private(set) var latest: Date?

    /// - Parameter latest: the newest change that was still waiting when KlipLoft Mini last quit.
    init(latest: Date? = nil) {
        since = latest
        self.latest = latest
    }

    var isWaiting: Bool { since != nil }

    mutating func changed(at date: Date) {
        if since == nil { since = date }
        latest = date
    }

    /// An upload that began at `start` finished: it sent every change saved before that.
    mutating func uploaded(startedAt start: Date) {
        guard let since, let latest else { return }
        if latest <= start {
            self.since = nil
            self.latest = nil
        } else {
            // Changed again while it ran. When exactly the first of those was isn't known, only
            // that it was after the upload began.
            self.since = max(since, start)
        }
    }

    /// - Parameter ableSince: when uploading last became possible (launch, wake or network back);
    ///   nil while offline.
    func isStuck(now: Date, ableSince: Date?) -> Bool {
        guard let since, let ableSince else { return false }
        return now.timeIntervalSince(max(since, ableSince)) >= Self.stuckAfter
    }
}
