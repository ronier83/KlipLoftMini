import AppKit
import ImageIO
import LinkPresentation
import Network
import SwiftData
import UniformTypeIdentifiers

/// Fetches a link clip's page title and preview image (the page's og:image) the first time
/// its card is shown, and stores them on the clip. Like Paste, this contacts the linked site,
/// so it can be turned off in Settings.
enum LinkPreviews {
    /// The previews being fetched, by clip and address: an edited link fetches its new page even
    /// while the old one is still loading.
    private static var inFlight: Set<String> = []

    static func fetchIfNeeded(for item: ClipItem, in context: ModelContext) async {
        guard item.kind == .link, !item.linkPreviewFetched,
              UserDefaults.standard.bool(forKey: Prefs.linkPreviews),
              let text = item.text, let url = URL(string: text)
        else { return }
        let key = "\(item.id.uuidString) \(text)"
        guard inFlight.insert(key).inserted else { return }
        defer { inFlight.remove(key) }
        // Offline, the preview waits until the row is shown again, rather than counting as fetched.
        guard await isOnline() else { return }

        let provider = LPMetadataProvider()
        provider.timeout = 10
        let metadata: LPLinkMetadata?
        do {
            metadata = try await provider.startFetchingMetadata(for: url)
        } catch {
            if Task.isCancelled || Self.isConnectionLoss(error) { return }
            // The network may have gone away meanwhile, whatever the error says.
            guard await isOnline() else { return }
            metadata = nil
        }
        var imageData: Data?
        if let imageProvider = metadata?.imageProvider,
           let raw = await loadImageData(from: imageProvider) {
            imageData = await Task.detached(priority: .utility) { downsampledJPEG(raw, maxPixelSize: 1200) }.value
        }

        // The clip may have been deleted, or its address edited, while the page loaded.
        guard !item.isDeleted, item.modelContext != nil, item.text == text else { return }
        item.linkTitle = metadata?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        item.linkImageData = imageData
        // Marked even when the page couldn't be read, so unreachable pages aren't retried on every redraw.
        item.linkPreviewFetched = true
        try? context.save()
    }

    /// Whether the Mac has a network connection right now. In a task of its own, so a row scrolling
    /// away (which cancels the fetch's task) doesn't cut the check short.
    private static func isOnline() async -> Bool {
        await Task {
            for await path in NWPathMonitor() { return path.status == .satisfied }
            return true
        }.value
    }

    /// Whether a fetch failed because this Mac lost its connection, not because of the page.
    static func isConnectionLoss(_ error: Error) -> Bool {
        let codes = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed]
        var next: NSError? = error as NSError
        while let current = next {
            if current.domain == NSURLErrorDomain, codes.contains(current.code) { return true }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private static func loadImageData(from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(for: .image) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    /// Re-encodes the page image small enough to keep the store light.
    nonisolated private static func downsampledJPEG(_ data: Data, maxPixelSize: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
              ] as CFDictionary)
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
