import AppKit
import CloudKit
import ImageIO
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import XCTest

/// The tests build the app's own files into their bundle, so the app never launches: no shortcut, no
/// clipboard watching, no iCloud. The history is a temporary one (`AppModel.storeDirectory`), and
/// pasteboard tests use a pasteboard of their own.
@MainActor
final class BugFixTests: XCTestCase {
    private let model = AppModel.shared
    private var context: ModelContext { model.context }

    override func setUp() async throws {
        XCTAssertTrue(AppModel.storeDirectory.path.contains("KlipTests-"), "tests must never open a real history")
        for item in try context.fetch(FetchDescriptor<ClipItem>()) { context.delete(item) }
        try context.save()
        model.rebuildTagIndex()
        model.listHasFocus = false
        model.mouseActive = false
        model.previewItemID = nil
        model.query = ""
        model.mode = .recent
        model.selectedIndex = 0
        model.refresh()
    }

    @discardableResult
    private func addClip(_ text: String, ago: TimeInterval) -> ClipItem {
        let item = ClipItem(draft: .text(text, rtf: nil, sourceBundleID: nil, sourceAppName: nil))
        item.createdAt = .now.addingTimeInterval(-ago)
        context.insert(item)
        return item
    }

    private func addClips(_ count: Int) throws {
        for index in 0..<count { addClip("row \(index)", ago: Double(1000 + index)) }
        try context.save()
        model.refresh()
    }

    // MARK: The list keeps its place

    func testHistoryChangeKeepsPagesSelectionAndPreview() throws {
        try addClips(300)
        model.rowAppeared(at: 59)
        model.rowAppeared(at: 119)
        let id = model.rows[150].id
        model.selectedIndex = 150
        model.previewItemID = id
        let resets = model.listResetToken

        addClip("new", ago: 0)
        try context.save()
        model.historyChanged()

        XCTAssertEqual(model.previewItemID, id)
        XCTAssertEqual(model.selectedRow?.id, id)
        XCTAssertEqual(model.selectedIndex, 151)
        XCTAssertEqual(model.listResetToken, resets, "the list must not scroll back to the top")
    }

    func testSelectionAtTheEndOfAPageSurvivesNewClips() throws {
        try addClips(100)
        let id = model.rows[59].id
        model.selectedIndex = 59
        for index in 0..<5 { addClip("new \(index)", ago: Double(index)) }
        try context.save()
        model.historyChanged()
        XCTAssertEqual(model.selectedRow?.id, id)
    }

    func testFirstRowFollowsTheClipOnlyWhenChosen() throws {
        try addClips(5)
        let first = model.rows[0].id
        model.listHasFocus = true
        addClip("new", ago: 0)
        try context.save()
        model.historyChanged()
        XCTAssertEqual(model.selectedRow?.id, first)

        // Nothing chosen: Return in the search picks the newest clip.
        model.listHasFocus = false
        model.selectedIndex = 0
        let resets = model.listResetToken
        let newer = addClip("newer", ago: -1)
        try context.save()
        model.historyChanged()
        XCTAssertEqual(model.selectedRow?.id, newer.id)
        XCTAssertGreaterThan(model.listResetToken, resets, "the list must show the clip Return would pick")
    }

    func testDeletingTheSelectedClipSelectsTheNextOne() throws {
        try addClips(5)
        model.selectedIndex = 2
        let next = model.rows[3].id
        guard case .clip(let item) = model.rows[2] else { return XCTFail() }
        model.delete(item)
        XCTAssertEqual(model.selectedRow?.id, next)
    }

    func testStillPointerDoesNotTakeTheSelectionAfterAChange() throws {
        try addClips(5)
        let id = model.rows[2].id
        model.selectedIndex = 2
        model.mouseActive = true
        let still = model.lastMouseLocation
        let point = CGPoint(x: model.listFrame.midX, y: model.listFrame.minY + 10)
        addClip("new", ago: 0)
        try context.save()
        model.historyChanged()
        model.rowFrames = [model.rows[2].id: CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10)]
        model.checkPointer(screenLocation: still, point: point)
        XCTAssertEqual(model.selectedRow?.id, id)
        model.checkPointer(screenLocation: NSPoint(x: still.x + 5, y: still.y), point: point)
        XCTAssertEqual(model.selectedIndex, 2)
        model.rowFrames = [:]
    }

    /// The selected row's pill needs the list's padding around it, or the panel's edge cuts its corners.
    func testFirstAndLastRowsKeepTheirPadding() async throws {
        try addClips(30)
        // Never on screen: the view only needs a window to lay itself out in.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: SpotlightLayout.windowWidth, height: SpotlightLayout.height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SpotlightView(model: model))
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil; model.rowFrames = [:] }
        func settle() async throws {
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        func topGap() throws -> CGFloat { try XCTUnwrap(model.rowFrames[model.rows[0].id]).minY - model.listFrame.minY }

        try await settle()
        XCTAssertEqual(try topGap(), 8, accuracy: 0.5, "on opening")
        model.refresh()
        model.focusToken += 1
        try await settle()
        XCTAssertEqual(try topGap(), 8, accuracy: 0.5, "scrolled to the top")

        model.selectedIndex = 29
        try await settle()
        let last = try XCTUnwrap(model.rowFrames[model.rows[29].id])
        XCTAssertEqual(model.listFrame.maxY - last.maxY, 8, accuracy: 0.5, "last row")
        model.selectedIndex = 0
        try await settle()
        XCTAssertEqual(try topGap(), 8, accuracy: 0.5, "back up with the arrow keys")
    }

    // MARK: Search

    func testEveryMatchCanBeReached() throws {
        for index in 0..<55 { addClip("invoice \(index)", ago: Double(100 + index)) }
        for index in 0..<20 {
            let file = ClipItem(draft: ClipDraft(kind: .file, filePaths: ["/tmp/invoice-\(index).pdf"]))
            file.createdAt = .now.addingTimeInterval(-Double(5000 + index))
            context.insert(file)
        }
        try context.save()
        model.rebuildTagIndex()
        model.query = "invoice"
        model.finishSearch()
        XCTAssertEqual(model.matchCount, 75)
        XCTAssertEqual(model.rows.count, 60)
        model.rowAppeared(at: 59)
        XCTAssertEqual(model.rows.count, 75)
        XCTAssertEqual(Set(model.rows.map(\.id)).count, 75)
    }

    func testReturnRightAfterTypingUsesTheNewSearch() throws {
        try addClips(100)
        model.query = "row 77"
        model.finishSearch()
        guard case .clip(let item) = model.selectedRow else { return XCTFail() }
        XCTAssertEqual(item.text, "row 77")
    }

    // MARK: Pasting

    func testClipWithNothingToCopyLeavesThePasteboardAlone() {
        let pasteboard = NSPasteboard(name: .init("KlipLoftMiniTests"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("copied before", forType: .string)

        let image = ClipItem(draft: ClipDraft(kind: .image))
        image.imageIsLocalOnly = true
        context.insert(image)
        XCTAssertFalse(PasteService.write(image, plainText: false, to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "copied before")

        XCTAssertTrue(PasteService.write(addClip("hello", ago: 0), plainText: false, to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "hello")
    }

    // MARK: Photos

    /// A 40 × 20 image, red on its left half and blue on its right, tagged with an orientation.
    private func photo(orientation: Int, type: UTType = .jpeg) throws -> Data {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        bitmap.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        bitmap.fill(CGRect(x: 20, y: 0, width: 20, height: 20))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(bitmap.makeImage()), [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testPhotoStoredOnItsSideIsSavedUpright() throws {
        let draft = try XCTUnwrap(ClipDraft.image(from: photo(orientation: 6), sourceBundleID: nil, sourceAppName: nil))
        XCTAssertEqual([draft.imageWidth, draft.imageHeight], [20, 40])
        let saved = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(draft.imageData)))
        XCTAssertEqual([saved.pixelsWide, saved.pixelsHigh], [20, 40])
        // Orientation 6 is shown turned clockwise: the stored left side ends up on top.
        let top = try XCTUnwrap(saved.colorAt(x: 10, y: 5)), bottom = try XCTUnwrap(saved.colorAt(x: 10, y: 34))
        XCTAssertGreaterThan(top.redComponent, top.blueComponent)
        XCTAssertGreaterThan(bottom.blueComponent, bottom.redComponent)
    }

    func testUprightImagesKeepTheirSizeAndPNGsTheirBytes() throws {
        let jpeg = try XCTUnwrap(ClipDraft.image(from: photo(orientation: 1), sourceBundleID: nil, sourceAppName: nil))
        XCTAssertEqual([jpeg.imageWidth, jpeg.imageHeight], [40, 20])
        let png = try photo(orientation: 1, type: .png)
        XCTAssertEqual(ClipDraft.image(from: png, sourceBundleID: nil, sourceAppName: nil)?.imageData, png)
    }

    // MARK: Editing

    func testEditedLinkDropsTheOldPage() {
        let link = addClip("https://old.example/a", ago: 0)
        link.linkTitle = "Old page"
        link.linkImageData = Data([1])
        link.linkPreviewFetched = true
        model.updateText(of: link, to: "https://new.example/b")
        XCTAssertNil(link.linkTitle)
        XCTAssertNil(link.linkImageData)
        XCTAssertFalse(link.linkPreviewFetched)
    }

    func testTypeChangesOnlyWhenEditingEnds() {
        let item = addClip("see https://a.example/x", ago: 0)
        model.updateText(of: item, to: "https://a.example/x", stillTyping: true)
        XCTAssertEqual(item.kind, .text)
        model.updateText(of: item, to: "https://a.example/x")
        XCTAssertEqual(item.kind, .link)
    }

    func testBlankTextIsNotSaved() {
        let item = addClip("hello", ago: 0)
        model.updateText(of: item, to: "", stillTyping: true)
        model.updateText(of: item, to: " \n")
        XCTAssertEqual(item.text, "hello")
        model.updateText(of: item, to: "hello there", stillTyping: true)
        XCTAssertEqual(item.text, "hello there")
    }

    // MARK: iCloud and link previews

    func testFailedAccountCheckIsNotASignOut() {
        let synced = CloudSync.Status.upToDate(.now)
        XCTAssertEqual(CloudSync.status(synced, afterCheck: nil), synced)
        XCTAssertEqual(CloudSync.status(synced, afterCheck: .couldNotDetermine), synced)
        XCTAssertEqual(CloudSync.status(synced, afterCheck: .noAccount), .noAccount)
        XCTAssertEqual(CloudSync.status(.noAccount, afterCheck: .available), .syncing)
        XCTAssertEqual(CloudSync.status(.noAccount, afterCheck: nil), .noAccount)
    }

    func testSyncNowSettlesAfterAFailure() {
        let date = Date.now
        XCTAssertEqual(CloudSync.settledStatus(from: .failed("x"), lastSynced: date), .failed("x"))
        XCTAssertEqual(CloudSync.settledStatus(from: .syncing, lastSynced: date), .upToDate(date))
        XCTAssertEqual(CloudSync.settledStatus(from: .syncing, lastSynced: nil), .syncing)
    }

    func testChangesWaitUntilAnUploadThatStartedAfterThem() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
        var pending = PendingUpload()
        XCTAssertFalse(pending.isWaiting)
        pending.changed(at: at(10))
        pending.changed(at: at(20))
        XCTAssertEqual(pending.since, at(10))
        pending.uploaded(startedAt: at(5))
        XCTAssertEqual(pending.since, at(10), "An upload from before the changes didn't send them")
        pending.uploaded(startedAt: at(15))
        XCTAssertEqual(pending.since, at(15), "Changed again while it ran")
        pending.uploaded(startedAt: at(20))
        XCTAssertFalse(pending.isWaiting)
        XCTAssertNil(pending.latest)
    }

    func testWaitingChangesAreStuckOnlyWhileUploadingWasPossible() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let later = start.addingTimeInterval(PendingUpload.stuckAfter)
        let pending = PendingUpload(latest: start)
        XCTAssertTrue(pending.isStuck(now: later, ableSince: start))
        XCTAssertFalse(pending.isStuck(now: later.addingTimeInterval(-1), ableSince: start))
        XCTAssertFalse(pending.isStuck(now: later, ableSince: nil), "Offline")
        XCTAssertFalse(pending.isStuck(now: later, ableSince: start.addingTimeInterval(60)), "Just woke up")
        XCTAssertFalse(PendingUpload().isStuck(now: later, ableSince: start))
    }

    func testOnlyALostConnectionIsRetried() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertTrue(LinkPreviews.isConnectionLoss(offline))
        XCTAssertTrue(LinkPreviews.isConnectionLoss(NSError(domain: "LPErrorDomain", code: 2, userInfo: [NSUnderlyingErrorKey: offline])))
        XCTAssertFalse(LinkPreviews.isConnectionLoss(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)))
    }
}
