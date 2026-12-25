import AppKit
import CloudKit
import CoreData
import Network
import os
import Security
import SwiftData

/// iCloud sync. SwiftData mirrors the clip store to the user's private CloudKit database
/// (through NSPersistentCloudKitContainer), which uploads and downloads only the records that
/// changed since the last sync, so a new Mac gets the whole history once and then only deltas.
/// The history capacity setting syncs through iCloud key-value storage, since each Mac's
/// pruning deletes clips everywhere.
@Observable
final class CloudSync {
    static let containerID = "iCloud.com.ronerez.Klip"
    /// The sizes Settings offers for the image limit, in MB, and the one a new install uses.
    static let syncedImageLimitOptions = [1, 3, 5, 7, 10]
    static let defaultSyncedImageLimitMB = 7

    /// The chosen limit in MB; a value from an old or hand-edited setting falls back to the default.
    static var syncedImageLimitMB: Int {
        let chosen = UserDefaults.standard.integer(forKey: Prefs.syncedImageLimitMB)
        return syncedImageLimitOptions.contains(chosen) ? chosen : defaultSyncedImageLimitMB
    }

    /// Larger images stay on the Mac that copied them (see `LocalImage`). Applies when a clip is
    /// saved, so changing it leaves clips already copied where they are.
    static var maxSyncedImageBytes: Int { syncedImageLimitMB * 1024 * 1024 }

    /// Whether this build is signed for KlipLoft's iCloud container. Only the official builds are;
    /// a build from source is signed with its own team, which can't use it, so it keeps its history
    /// on the Mac and Settings shows no iCloud section.
    static let isAvailable: Bool = {
        guard let task = SecTaskCreateFromSelf(nil),
              let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String]
        else { return false }
        return containers.contains(containerID)
    }()

    /// Read before Prefs defaults are registered, when the store is opened.
    static var isEnabled: Bool {
        guard isAvailable else { return false }
        // bool(forKey:) also reads "NO" from a launch argument (-iCloudSync NO), which arrives as a string.
        return UserDefaults.standard.object(forKey: Prefs.iCloudSync) == nil || UserDefaults.standard.bool(forKey: Prefs.iCloudSync)
    }

    /// Whether history may be pruned yet: not until a new Mac has downloaded what's in iCloud.
    static var canPrune: Bool {
        !isEnabled || UserDefaults.standard.bool(forKey: Prefs.iCloudImportedOnce)
    }

    enum Status: Equatable {
        case off
        case noAccount
        case syncing
        /// Nothing is running, and changes made here since this date aren't in iCloud yet.
        case waitingToUpload(Date)
        case upToDate(Date)
        case failed(String)

        /// Syncing or about to: shown with `syncingTitle` and `syncingDetails`.
        var isInProgress: Bool {
            switch self {
            case .syncing, .waitingToUpload: true
            default: false
            }
        }
    }

    private(set) var status: Status = {
        #if DEBUG
        // Testing the iCloud button without a real sync: -KlipFakeSyncStatus syncing|stuck|waiting|waitingStuck
        if ["syncing", "stuck"].contains(UserDefaults.standard.string(forKey: "KlipFakeSyncStatus")) { return .syncing }
        if UserDefaults.standard.string(forKey: "KlipFakeSyncStatus") == "waiting" { return .waitingToUpload(.now.addingTimeInterval(-3 * 60)) }
        if UserDefaults.standard.string(forKey: "KlipFakeSyncStatus") == "waitingStuck" { return .waitingToUpload(.now.addingTimeInterval(-20 * 60)) }
        #endif
        return isEnabled ? .syncing : .off
    }()

    /// What the sync engine is doing, for the Syncing text. Apple reports no counts, only
    /// the kind of work and when it began.
    struct Activity: Equatable {
        enum Kind { case setup, download, upload, other }
        let kind: Kind
        let started: Date
    }

    /// The oldest sync still running; nil when idle (or after Sync Now, which starts no event).
    private(set) var activity: Activity? = {
        #if DEBUG
        // -KlipFakeSyncStatus stuck: an upload that began 45 minutes ago.
        if UserDefaults.standard.string(forKey: "KlipFakeSyncStatus") == "stuck" {
            return Activity(kind: .upload, started: .now.addingTimeInterval(-45 * 60))
        }
        #endif
        return nil
    }()
    /// The last sync that finished cleanly, kept across launches.
    private(set) var lastSynced = UserDefaults.standard.object(forKey: Prefs.iCloudLastSynced) as? Date
    /// Running syncs by event ID: a long upload can outlast short imports that start and end meanwhile.
    @ObservationIgnored private var running: [UUID: NSPersistentCloudKitContainer.Event] = [:]
    /// After this long the status explains that a big history takes a while, so it doesn't read as stuck.
    private static let longSync: TimeInterval = 120
    /// A sync still running after this long is treated as stuck. Apple's sync engine can hang on one
    /// request and turn away every later one ("another request is active") until the app restarts.
    private static let stuckAfter: TimeInterval = 30 * 60

    /// Whether the oldest running sync, or a change waiting to upload, has gone on so long that only
    /// a restart will clear it.
    func isStuck(now: Date) -> Bool {
        if case .waitingToUpload = status { return pending.isStuck(now: now, ableSince: wasOnline ? ableSince : nil) }
        guard status == .syncing, let activity else { return false }
        return now.timeIntervalSince(activity.started) > Self.stuckAfter
    }

    /// Changes made on this Mac that no finished upload has sent yet.
    private var pending: PendingUpload = {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "KlipFakeSyncStatus") == "waitingStuck" { return PendingUpload(latest: .now.addingTimeInterval(-20 * 60)) }
        #endif
        return PendingUpload(latest: UserDefaults.standard.object(forKey: Prefs.iCloudWaitingChange) as? Date)
    }()
    /// When uploading last became possible: launch, wake or network back. A change that waited
    /// through a night's sleep isn't stuck.
    @ObservationIgnored private var ableSince: Date = {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "KlipFakeSyncStatus") == "waitingStuck" { return .distantPast }
        #endif
        return .now
    }()
    /// Most uploads start by themselves within a second; the status says Waiting only after this.
    private static let waitingGrace: TimeInterval = 10
    /// Runs while changes are waiting, to show it.
    @ObservationIgnored private var uploadWatch: Task<Void, Never>?

    /// Called after each completed download, and when another Mac changes the history capacity.
    @ObservationIgnored var onImport: (() -> Void)?
    @ObservationIgnored var onCapacityChange: (() -> Void)?
    /// Called when no iCloud account is available, so nothing will download.
    @ObservationIgnored var onAccountUnavailable: (() -> Void)?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    /// Saves the clip store, so a nudge also sends what hasn't been uploaded yet.
    @ObservationIgnored var saveStore: (() -> Void)?
    /// Downloads arrive by push, and a Mac that sleeps or loses its network can miss one; nothing
    /// then fetches until the app is next active, which a menu bar app rarely is. So KlipLoft
    /// nudges the sync engine on wake, when the network returns, when the drawer opens, and
    /// after a quiet stretch. Not more often than this, so CloudKit doesn't throttle it.
    private static let nudgeGap: TimeInterval = 60
    /// A sync or nudge older than this counts as stale, and the timer nudges again.
    private static let staleAfter: TimeInterval = 15 * 60
    @ObservationIgnored private var lastNudge: Date?
    @ObservationIgnored private var staleTimer: Timer?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var wasOnline = true

    /// Watches sync events from the start: the store begins its setup and first upload as soon
    /// as it's opened, before `start`, and a missed start event would leave Syncing without
    /// its phase until that sync ends. Captures only this object, since AppModel is still being made.
    init() {
        guard Self.isEnabled else { return }
        observers.append(NotificationCenter.default.addObserver(forName: NSPersistentCloudKitContainer.eventChangedNotification, object: nil, queue: .main) { [weak self] note in
            guard let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey] as? NSPersistentCloudKitContainer.Event else { return }
            MainActor.assumeIsolated { self?.handle(event) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] note in
            let syncs = Self.touchesSyncedModels(note.userInfo)
            MainActor.assumeIsolated {
                if syncs { self?.noteChange() }
            }
        })
        watchUpload()
    }

    /// - Parameter storeWasEmpty: a new Mac waits for the capacity other Macs set instead of
    ///   publishing its own default.
    func start(storeWasEmpty: Bool) {
        guard Self.isEnabled else { return }
        NSApp.registerForRemoteNotifications()

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { _ in
            Task { @MainActor in await AppModel.shared.sync.refreshAccount() }
        })

        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                AppModel.shared.sync.ableSince = .now
                AppModel.shared.sync.nudge("wake")
            }
        })
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            MainActor.assumeIsolated { AppModel.shared.sync.networkChanged(online: online) }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
        staleTimer = Timer.scheduledTimer(withTimeInterval: 5 * 60, repeats: true) { _ in
            MainActor.assumeIsolated { AppModel.shared.sync.nudgeIfStale() }
        }

        let settings = NSUbiquitousKeyValueStore.default
        observers.append(center.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: settings, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.sync.pullCapacity() }
        })
        settings.synchronize()
        if settings.object(forKey: Prefs.historyCapacity) == nil, !storeWasEmpty {
            pushCapacity(HistoryCapacity.current)
        } else {
            pullCapacity()
        }
        Task { await refreshAccount() }
    }

    func pushCapacity(_ capacity: HistoryCapacity) {
        guard Self.isEnabled else { return }
        NSUbiquitousKeyValueStore.default.set(capacity.rawValue, forKey: Prefs.historyCapacity)
    }

    private func pullCapacity() {
        guard let value = (NSUbiquitousKeyValueStore.default.object(forKey: Prefs.historyCapacity) as? NSNumber)?.intValue,
              HistoryCapacity(rawValue: value) != nil,
              value != HistoryCapacity.current.rawValue
        else { return }
        UserDefaults.standard.set(value, forKey: Prefs.historyCapacity)
        onCapacityChange?()
    }

    private func handle(_ event: NSPersistentCloudKitContainer.Event) {
        let type = switch event.type {
        case .setup: "setup"
        case .import: "download"
        case .export: "upload"
        @unknown default: "other"
        }
        if event.endDate == nil {
            EventLog.sync.notice("\(type, privacy: .public) started")
        } else {
            EventLog.sync.notice("\(type, privacy: .public) \(event.succeeded ? "done" : "failed", privacy: .public)")
        }
        guard let end = event.endDate else {
            running[event.identifier] = event
            updateActivity()
            if status != .noAccount { status = .syncing }
            return
        }
        running[event.identifier] = nil
        updateActivity()
        if event.type == .export, event.succeeded {
            pending.uploaded(startedAt: event.startDate)
            UserDefaults.standard.set(pending.latest, forKey: Prefs.iCloudWaitingChange)
        }
        guard event.succeeded else {
            // Signed out of iCloud: the sync engine still runs and fails, and its raw error
            // ("Unable to initialize without an iCloud account (CKAccountStatusNoAccount)") would
            // replace the "Sign in to iCloud" message that the account check already showed.
            if status == .noAccount || Self.isNoAccountError(event.error) {
                status = .noAccount
            } else {
                status = .failed(event.error?.localizedDescription ?? "Sync failed.")
            }
            return
        }
        lastSynced = end
        UserDefaults.standard.set(end, forKey: Prefs.iCloudLastSynced)
        // Another sync is still going (say, a long upload while a quick import finished): keep showing it.
        if running.isEmpty { status = settled(.upToDate(end)) }
        if event.type == .import {
            UserDefaults.standard.set(true, forKey: Prefs.iCloudImportedOnce)
            onImport?()
        }
    }

    private func updateActivity() {
        activity = running.values.min { $0.startDate < $1.startDate }.map { event in
            let kind: Activity.Kind = switch event.type {
            case .setup: .setup
            case .import: .download
            case .export: .upload
            @unknown default: .other
            }
            return Activity(kind: kind, started: event.startDate)
        }
    }

    // MARK: Changes waiting to upload

    /// Whether a save changed anything that syncs; what stays on this Mac doesn't count.
    nonisolated private static func touchesSyncedModels(_ info: [AnyHashable: Any]?) -> Bool {
        let synced: Set = [Schema.entityName(for: ClipItem.self), Schema.entityName(for: Pinboard.self), Schema.entityName(for: SourceApp.self)]
        let keys: [ModelContext.NotificationKey] = [.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers]
        return keys.contains { key in
            (info?[key.rawValue] as? [PersistentIdentifier])?.contains { synced.contains($0.entityName) } ?? false
        }
    }

    private func noteChange() {
        pending.changed(at: .now)
        UserDefaults.standard.set(pending.latest, forKey: Prefs.iCloudWaitingChange)
        watchUpload()
    }

    /// `status`, unless it says up to date while changes are still waiting to go out.
    private func settled(_ status: Status) -> Status {
        if case .upToDate = status, let since = pending.since { return .waitingToUpload(since) }
        return status
    }

    /// Says in the status that changes are waiting, until everything is uploaded.
    private func watchUpload() {
        guard uploadWatch == nil, pending.isWaiting else { return }
        uploadWatch = Task { @MainActor [weak self] in
            var wait = Self.waitingGrace
            while true {
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !Task.isCancelled else { return }
                guard self.pending.isWaiting else { break }
                // Copying often keeps a change waiting at any moment, so go by the oldest one's age.
                let age = Date.now.timeIntervalSince(self.pending.since ?? .now)
                if self.running.isEmpty, age >= Self.waitingGrace { self.status = self.settled(self.status) }
                // A change just made is looked at again when its grace is over.
                wait = age < Self.waitingGrace ? Self.waitingGrace - age : 30
            }
            self?.uploadWatch = nil
        }
    }

    /// The Syncing headline: "Uploading to iCloud · started 3 minutes ago".
    /// While changes wait: "Waiting to upload · changed 3 minutes ago".
    func syncingTitle(now: Date) -> String {
        if case .waitingToUpload(let since) = status {
            let when = since.formatted(.relative(presentation: .named))
            return isStuck(now: now) ? "Changes aren't uploading · changed \(when)" : "Waiting to upload · changed \(when)"
        }
        guard let activity else { return "Syncing with iCloud…" }
        if isStuck(now: now) {
            return "iCloud sync is stuck · started \(activity.started.formatted(.relative(presentation: .named)))"
        }
        let action = switch activity.kind {
        case .setup: "Connecting to iCloud"
        case .download: "Downloading from iCloud"
        case .upload: "Uploading to iCloud"
        case .other: "Syncing with iCloud"
        }
        return "\(action) · started \(activity.started.formatted(.relative(presentation: .named)))"
    }

    /// Lines under the Syncing headline: when it last finished, and reassurance on long syncs.
    func syncingDetails(now: Date) -> [String] {
        var lines: [String] = []
        if isStuck(now: now) {
            lines.append("Restart KlipLoft Mini to get it going again.")
        } else if case .waitingToUpload = status {
            lines.append("Your other devices don't have your latest changes yet.")
        } else if let activity, now.timeIntervalSince(activity.started) > Self.longSync {
            lines.append("Large histories can take several minutes. You can keep using KlipLoft Mini.")
        }
        if let lastSynced {
            lines.append("Last synced \(lastSynced.formatted(.relative(presentation: .named)))")
        }
        return lines
    }

    /// Sends any changes that haven't been uploaded yet, rechecks the iCloud account and
    /// settings, and shows Syncing meanwhile. Apple's sync engine has no call to fetch now:
    /// downloads arrive by push, usually within seconds.
    func syncNow(saving context: ModelContext) {
        guard Self.isEnabled else { return }
        let before = status
        lastNudge = .now
        EventLog.sync.notice("Sync Now")
        status = .syncing
        try? context.save()
        NSUbiquitousKeyValueStore.default.synchronize()
        Task {
            await refreshAccount()
            await settle(from: before)
        }
    }

    /// With nothing to upload no sync event follows, so Syncing settles back after a few seconds
    /// instead of staying on forever.
    private func settle(from before: Status) async {
        try? await Task.sleep(for: .seconds(4))
        if status == .syncing, running.isEmpty { status = settled(Self.settledStatus(from: before, lastSynced: lastSynced)) }
    }

    /// What an idle sync engine shows again: how the last sync ended. Still Syncing on a Mac that
    /// never synced, which is waiting for its first download.
    static func settledStatus(from before: Status, lastSynced: Date?) -> Status {
        switch before {
        case .off, .upToDate, .failed: before
        case .syncing, .waitingToUpload, .noAccount: lastSynced.map(Status.upToDate) ?? .syncing
        }
    }

    /// Does what Sync Now does, quietly: saves, rechecks the account and settings, and leaves
    /// the status to the sync events that follow. Skipped within a minute of the last nudge.
    func nudge(_ reason: String) {
        // Also while no account was found: the check below is what notices a sign-in.
        guard Self.isEnabled else { return }
        if let lastNudge, Date.now.timeIntervalSince(lastNudge) < Self.nudgeGap { return }
        lastNudge = .now
        EventLog.sync.notice("nudge: \(reason, privacy: .public)")
        saveStore?()
        NSUbiquitousKeyValueStore.default.synchronize()
        Task { await refreshAccount() }
    }

    private func networkChanged(online: Bool) {
        defer { wasOnline = online }
        if online, !wasOnline {
            ableSince = .now
            nudge("network back")
        }
    }

    /// Nudges when neither a sync nor a nudge happened in the last 15 minutes.
    private func nudgeIfStale() {
        let latest = [lastSynced, lastNudge].compactMap { $0 }.max() ?? .distantPast
        if Date.now.timeIntervalSince(latest) > Self.staleAfter { nudge("quiet 15 min") }
    }

    /// A sync that failed only because no iCloud account is signed in: CloudKit's
    /// not-authenticated error, or the sync engine's "without an iCloud account" setup error.
    private static func isNoAccountError(_ error: Error?) -> Bool {
        guard let error else { return false }
        let errors = [error as NSError] + [(error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0 }
        return errors.contains { error in
            (error.domain == CKErrorDomain && error.code == CKError.Code.notAuthenticated.rawValue)
                || error.localizedDescription.contains("CKAccountStatusNoAccount")
        }
    }

    private func refreshAccount() async {
        let account = try? await CKContainer(identifier: Self.containerID).accountStatus()
        let before = status
        status = Self.status(before, afterCheck: account)
        // Only when signed out for sure: a failed check may still be followed by a download.
        if account == .noAccount { onAccountUnavailable?() }
        // Signed in again: usually a sync follows, but nothing promises one.
        if before == .noAccount, status == .syncing { Task { await settle(from: before) } }
    }

    /// The status after an account check. A check that couldn't tell (nil when it failed, as it can
    /// offline) changes nothing: it isn't a reason to ask for a sign-in.
    static func status(_ current: Status, afterCheck account: CKAccountStatus?) -> Status {
        switch account {
        case .available: current == .noAccount ? .syncing : current
        case .noAccount, .restricted, .temporarilyUnavailable: .noAccount
        default: current
        }
    }

    /// Sync is switched on or off when the store opens, so a change needs a relaunch.
    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Prefs.iCloudSync)
        let alert = NSAlert()
        alert.messageText = enabled ? "Turn on iCloud sync?" : "Turn off iCloud sync?"
        alert.informativeText = enabled
            ? "KlipLoft Mini will restart and sync your clipboard history and pinboards with your other devices."
            : "KlipLoft Mini will restart. Your history stays on this Mac but no longer syncs; clips already in iCloud stay there."
        alert.addButton(withTitle: "Restart KlipLoft Mini")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else {
            UserDefaults.standard.set(!enabled, forKey: Prefs.iCloudSync)
            return
        }
        relaunch()
    }

    static func relaunch() {
        let path = Bundle.main.bundlePath
        // Start the new copy only after this one has quit, so two never share the store.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }
}
