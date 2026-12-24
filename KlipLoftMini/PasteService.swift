import AppKit

/// Writes clips to the pasteboard. The user pastes with ⌘V themselves; the app never
/// simulates keystrokes, so it needs no Accessibility access.
enum PasteService {
    /// Several clips at once: text is joined line by line so it pastes as one block;
    /// files, images and mixed selections go on the pasteboard as separate items.
    static func write(_ items: [ClipItem], plainText: Bool) {
        guard items.count > 1 else {
            if let item = items.first { write(item, plainText: plainText) }
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if items.allSatisfy({ $0.kind.isTextual }) {
            pasteboard.setString(items.compactMap(\.text).joined(separator: "\n"), forType: .string)
            return
        }
        var objects: [NSPasteboardWriting] = []
        for item in items {
            switch item.kind {
            case .image:
                if let data = item.imagePayload, let image = NSImage(data: data) { objects.append(image) }
            case .file:
                objects.append(contentsOf: item.fileURLs as [NSURL])
            case .text, .link, .color:
                if let text = item.text { objects.append(text as NSString) }
            }
        }
        pasteboard.writeObjects(objects)
    }

    /// False when the clip has nothing to write, such as an image whose bytes are only on another
    /// Mac; the pasteboard is then left as it was.
    @discardableResult
    static func write(_ item: ClipItem, plainText: Bool, to pasteboard: NSPasteboard = .general) -> Bool {
        switch item.kind {
        case .image:
            guard let data = item.imagePayload, let image = NSImage(data: data) else { return false }
            pasteboard.clearContents()
            pasteboard.writeObjects([image])
        case .file:
            guard !item.filePaths.isEmpty else { return false }
            pasteboard.clearContents()
            pasteboard.writeObjects(item.fileURLs as [NSURL])
            // Like a Finder copy: the names as plain text, one per line, so a text field gets them.
            pasteboard.setString(item.fileURLs.map(\.lastPathComponent).joined(separator: "\r"), forType: .string)
        case .text, .link, .color:
            guard let text = item.text, !text.isEmpty else { return false }
            pasteboard.clearContents()
            if !plainText, let rtf = item.rtfData {
                pasteboard.setData(trimmedRTF(rtf, matching: text), forType: .rtf)
            }
            pasteboard.setString(text, forType: .string)
        }
        return true
    }

    /// A Word selection that runs to the end of a paragraph carries the paragraph mark in its RTF
    /// but not in its plain text, so the paste gained a hard return the clip doesn't show.
    /// Drops trailing line breaks the RTF has beyond the clip's own text.
    static func trimmedRTF(_ rtf: Data, matching text: String) -> Data {
        var attributes: NSDictionary?
        guard let rich = try? NSMutableAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: &attributes) else { return rtf }
        let wanted = text.reversed().prefix(while: \.isNewline).count
        let trailing = rich.string.reversed().prefix(while: \.isNewline)
        guard trailing.count > wanted else { return rtf }
        let cut = trailing.prefix(trailing.count - wanted).reduce(0) { $0 + $1.utf16.count }
        rich.deleteCharacters(in: NSRange(location: rich.length - cut, length: cut))
        var docAttributes = attributes as? [NSAttributedString.DocumentAttributeKey: Any] ?? [:]
        docAttributes[.documentType] = NSAttributedString.DocumentType.rtf
        return (try? rich.data(from: NSRange(location: 0, length: rich.length), documentAttributes: docAttributes)) ?? rtf
    }
}
