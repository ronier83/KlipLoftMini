import AppKit
import QuartzCore

// Ported from KlipLoft (Klip-AppStore/Klip/PanelController.swift), so Mini's banners look the same.

/// The banner's outline, after the Dynamic Island: hanging from the top edge of the screen, with
/// concave shoulders where it meets the edge and big round corners at the bottom. In y-down
/// coordinates: `body.minY` is the screen's top edge, and the shoulders reach `shoulder` past the
/// body on each side. Always the same elements in the same order, so one outline can spring into
/// another.
enum IslandPath {
    static func make(body: CGRect, shoulder r: CGFloat, bottomRadius: CGFloat) -> CGPath {
        let radius = max(0, min(bottomRadius, body.height - r, body.width / 2))
        // A quarter circle's control points sit this far from the corner.
        let c = radius * 0.4477
        let (x0, x1, top, bottom) = (body.minX, body.maxX, body.minY, body.maxY)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x0 - r, y: top))
        path.addLine(to: CGPoint(x: x1 + r, y: top))
        path.addQuadCurve(to: CGPoint(x: x1, y: top + r), control: CGPoint(x: x1, y: top))
        path.addLine(to: CGPoint(x: x1, y: bottom - radius))
        path.addCurve(to: CGPoint(x: x1 - radius, y: bottom), control1: CGPoint(x: x1, y: bottom - c), control2: CGPoint(x: x1 - c, y: bottom))
        path.addLine(to: CGPoint(x: x0 + radius, y: bottom))
        path.addCurve(to: CGPoint(x: x0, y: bottom - radius), control1: CGPoint(x: x0 + c, y: bottom), control2: CGPoint(x: x0, y: bottom - c))
        path.addLine(to: CGPoint(x: x0, y: top + r))
        path.addQuadCurve(to: CGPoint(x: x0 - r, y: top), control: CGPoint(x: x0, y: top))
        path.closeSubpath()
        return path
    }
}

/// The island's black fill. Its layer is a CAShapeLayer, so the outline itself can spring open.
private final class IslandShapeView: NSView {
    var shape: CAShapeLayer { layer as! CAShapeLayer }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        shape.fillColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func makeBackingLayer() -> CALayer { CAShapeLayer() }
}

/// Mini's one toast, as in KlipLoft: drawn like the Dynamic Island: always black, hanging from the top center of
/// the screen (out of the notch, on a Mac with one), with a symbol and a message, optionally
/// "Press ⌘ V to paste", or just the symbol. It springs open from a small pill and springs back
/// into it.
/// Plain AppKit views, no SwiftUI: in a SwiftUI hosting view the large card crashed Klip on
/// macOS 27.2 with the constraint-pass loop, even sized and placed in whole points.
final class ToastController {
    /// How far the concave shoulders reach past the island's sides.
    static let shoulder: CGFloat = 10
    /// The bottom corners' radius; a one-line island is a capsule at the bottom.
    static let bottomRadius: CGFloat = 30
    /// Clear room around the island, so the spring's small overshoot isn't cut off by the window.
    private static let slack: CGFloat = 8
    /// The see-through window the island lives in: roomy enough for every kind of toast, so it
    /// never resizes under an island that's showing (only grows for an unusually long message).
    private static let windowSize = CGSize(width: 900, height: 240)

    private let panel: NSPanel
    private let island = NSView()
    private let shapeView = IslandShapeView()
    private let content = NSView()
    /// Puts the content on the island's body, on a whole point so the text stays sharp.
    private lazy var contentLeading = content.leadingAnchor.constraint(equalTo: island.leadingAnchor)
    /// The island's outline open, and shrunk to the pill it opens from and closes into.
    private var openPath: CGPath?
    private var closedPath: CGPath?
    /// Bumped by every show, so a closing island's completions leave a newer one alone.
    private var generation = 0
    private let symbolView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")
    private let shortcutRow: NSStackView
    /// The card's padding, smaller around a lone symbol.
    private var padding: [NSLayoutConstraint] = []
    /// A square box for a lone symbol, so the icon-only toast is square too.
    private lazy var iconBox = [symbolView.widthAnchor.constraint(equalToConstant: 32),
                                symbolView.heightAnchor.constraint(equalToConstant: 32)]
    private var dismissWork: DispatchWorkItem?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 150),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        // White text on black, in Light Mode too, like the Dynamic Island.
        panel.appearance = NSAppearance(named: .darkAqua)

        // First line: the symbol and the message ("Clip is ready").
        symbolView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 24, weight: .semibold)
        symbolView.contentTintColor = .controlAccentColor
        messageLabel.font = .systemFont(ofSize: 21, weight: .semibold)
        let titleRow = NSStackView(views: [symbolView, messageLabel])
        titleRow.spacing = 10

        // Second line: "Press ⌘ V to paste", the ⌘ symbol as on the key rather than the word "Command".
        shortcutRow = NSStackView(views: [
            Self.label("Press", size: 17, weight: .medium),
            Self.keycap(NSImageView(image: NSImage(systemSymbolName: "command", accessibilityDescription: "Command") ?? NSImage())),
            Self.keycap(Self.label("V", size: 16, weight: .semibold)),
            Self.label("to paste", size: 17, weight: .medium),
        ])
        shortcutRow.spacing = 8

        // Hidden rows take no space (`detachesHiddenViews`), so one card fits every kind of toast.
        let stack = NSStackView(views: [titleRow, shortcutRow])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        // Padding as constraints: a centered stack view ignores its own left and right insets.
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        padding = [
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            content.bottomAnchor.constraint(equalTo: stack.bottomAnchor),
        ]

        // The black shape fills the window, which keeps one size so one island can reshape into
        // the next; the content sizes itself and sits centered, flush with the top edge.
        shapeView.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        island.addSubview(shapeView)
        island.addSubview(content)
        NSLayoutConstraint.activate(padding + [
            shapeView.leadingAnchor.constraint(equalTo: island.leadingAnchor),
            shapeView.trailingAnchor.constraint(equalTo: island.trailingAnchor),
            shapeView.topAnchor.constraint(equalTo: island.topAnchor),
            shapeView.bottomAnchor.constraint(equalTo: island.bottomAnchor),
            contentLeading,
            content.topAnchor.constraint(equalTo: island.topAnchor),
        ])
        panel.contentView = island
    }

    /// - Parameters:
    ///   - shortcut: adds "Press ⌘ V to paste".
    ///   - iconOnly: just the symbol, in a small square; the message is only for VoiceOver.
    func show(_ message: String, symbol: String, shortcut: Bool = false, iconOnly: Bool = false) {
        dismissWork?.cancel()
        // Pin/copy from a context menu runs inside AppKit's constraint pass; never resize a
        // window from in there.
        DispatchQueue.main.async { [self] in
            let mouse = NSEvent.mouseLocation
            guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { return }
            // The size on the image itself, so the view measures the symbol at 24 points.
            symbolView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: iconOnly ? message : nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 24, weight: .semibold))
            messageLabel.stringValue = message
            messageLabel.isHidden = iconOnly
            shortcutRow.isHidden = iconOnly || !shortcut
            // Horizontal, vertical: roomy around text, tight around a lone symbol. Under a notch
            // the content starts below it, so nothing hides behind the camera.
            let notchHeight = screen.safeAreaInsets.top
            let notchWidth = Self.notchWidth(of: screen)
            iconBox.forEach { $0.isActive = iconOnly }
            let inset: (CGFloat, CGFloat) = iconOnly ? (14, 14) : (28, 18)
            padding[0].constant = inset.0
            padding[1].constant = inset.0
            padding[2].constant = inset.1 + notchHeight
            padding[3].constant = inset.1
            content.layoutSubtreeIfNeeded()
            let fitting = content.fittingSize
            // At least as wide as the notch, so the island grows out of it rather than beside it.
            let bodySize = CGSize(width: (max(fitting.width, notchWidth)).rounded(.up), height: fitting.height.rounded(.up))
            let side = Self.shoulder + Self.slack
            let size = CGSize(width: max(Self.windowSize.width, bodySize.width + 2 * side),
                              height: max(Self.windowSize.height, bodySize.height + Self.slack))

            // Hanging from the top edge, centered; aligned to the screen's pixels so the window
            // never sits on a half pixel. A shown island's outline is kept to spring from.
            let wasOpen = panel.isVisible && panel.alphaValue > 0
            let oldFrame = panel.frame
            let shownPath = shapeView.shape.presentation()?.path ?? shapeView.shape.path
            let frame = panel.backingAlignedRect(NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - size.height,
                                                        width: size.width, height: size.height), options: .alignAllEdgesNearest)
            if frame != oldFrame { panel.setFrame(frame, display: false) }

            let bounds = CGRect(origin: .zero, size: frame.size)
            let body = CGRect(x: ((bounds.width - bodySize.width) / 2).rounded(), y: 0, width: bodySize.width, height: bodySize.height)
            // Centered on the body, which is wider than the content under a wide notch.
            contentLeading.constant = body.minX + ((bodySize.width - fitting.width) / 2).rounded()
            island.layoutSubtreeIfNeeded()
            // The pill it opens from: the notch itself, or a small capsule on a screen without one.
            let pillWidth = notchWidth > 0 ? notchWidth : min(body.width, 150)
            let pill = CGRect(x: bounds.midX - pillWidth / 2, y: 0, width: pillWidth, height: min(body.height, max(30, notchHeight)))
            openPath = Self.layerPath(IslandPath.make(body: body, shoulder: Self.shoulder, bottomRadius: Self.bottomRadius), height: bounds.height)
            closedPath = Self.layerPath(IslandPath.make(body: pill, shoulder: Self.shoulder, bottomRadius: Self.bottomRadius), height: bounds.height)

            // An island already showing reshapes from where it is (moved into the new window's
            // coordinates: it stays centered and hanging from the top), else from the pill.
            var from = closedPath
            if wasOpen, let shownPath {
                var shift = CGAffineTransform(translationX: (frame.width - oldFrame.width) / 2, y: frame.height - oldFrame.height)
                from = shownPath.copy(using: &shift)
            }
            open(from: from)

            let work = DispatchWorkItem { [weak self] in self?.close() }
            dismissWork = work
            // Long enough to read what it says: the ⌘V line longest, a lone symbol shortest.
            let duration = iconOnly ? 1.2 : shortcut ? 2.5 : 1.5
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
        }
    }

    /// Springs the island open to `openPath` and fades its content in just behind the outline.
    /// With Reduce Motion it appears in place.
    private func open(from start: CGPath?) {
        generation += 1
        let current = generation
        let shape = shapeView.shape
        shape.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.path = openPath
        CATransaction.commit()
        Self.fade(panel, to: 1, duration: 0)
        Self.fade(content, to: 0, duration: 0)
        panel.orderFrontRegardless()

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            Self.fade(content, to: 1, duration: 0.15)
            return
        }
        // Damping ratio about 0.78: one soft settle, like the island, no wobble.
        let spring = CASpringAnimation(keyPath: "path")
        spring.fromValue = start
        spring.toValue = openPath
        spring.mass = 1
        spring.stiffness = 320
        spring.damping = 28
        spring.duration = spring.settlingDuration
        shape.add(spring, forKey: "open")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.generation == current else { return }
            Self.fade(self.content, to: 1, duration: 0.22)
        }
    }

    /// Fades the content out, then springs the island back into its pill and hides the window.
    private func close() {
        let current = generation
        Self.fade(content, to: 0, duration: 0.12) { [weak self] in
            guard let self, self.generation == current else { return }
            let shape = self.shapeView.shape
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if !reduceMotion {
                // Critically damped: it shrinks straight back, without bouncing.
                let spring = CASpringAnimation(keyPath: "path")
                spring.fromValue = shape.presentation()?.path ?? self.openPath
                spring.toValue = self.closedPath
                spring.mass = 1
                spring.stiffness = 320
                spring.damping = 36
                spring.duration = spring.settlingDuration
                shape.add(spring, forKey: "close")
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                shape.path = self.closedPath
                CATransaction.commit()
            }
            // Solid black while it shrinks; it only fades once it's nearly back to the pill.
            DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0 : 0.2)) { [weak self] in
                guard let self, self.generation == current else { return }
                Self.fade(self.panel, to: 0, duration: 0.15) { [weak self] in
                    guard let self, self.generation == current else { return }
                    self.panel.orderOut(nil)
                }
            }
        }
    }

    /// An `IslandPath` (y down) in the shape layer's coordinates (y up).
    private static func layerPath(_ path: CGPath, height: CGFloat) -> CGPath? {
        var flip = CGAffineTransform(translationX: 0, y: height).scaledBy(x: 1, y: -1)
        return path.copy(using: &flip)
    }

    /// The camera notch's width, or 0 on a screen without one.
    private static func notchWidth(of screen: NSScreen) -> CGFloat {
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else { return 0 }
        return max(0, screen.frame.width - left.width - right.width)
    }

    /// Animates a window's or view's opacity; a zero duration also stops a fade in progress.
    private static func fade(_ target: NSAnimatablePropertyContainer, to alpha: CGFloat, duration: TimeInterval,
                             completion: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            if let window = target as? NSWindow { window.animator().alphaValue = alpha }
            if let view = target as? NSView { view.animator().alphaValue = alpha }
        }, completionHandler: completion)
    }

    private static func label(_ text: String, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        return label
    }

    /// A key drawn like a keyboard key: the label centered on a faint white rounded square with a
    /// thin border, for the black island, at a fixed size so the layout never depends on the glyph.
    private static func keycap(_ content: NSView) -> NSView {
        if let image = content as? NSImageView {
            image.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            image.contentTintColor = .labelColor
        }
        let key = NSBox()
        key.boxType = .custom
        key.cornerRadius = 7
        key.borderWidth = 1
        key.borderColor = NSColor.white.withAlphaComponent(0.22)
        key.fillColor = NSColor.white.withAlphaComponent(0.14)
        key.contentViewMargins = .zero
        key.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        (key.contentView ?? key).addSubview(content)
        NSLayoutConstraint.activate([
            key.widthAnchor.constraint(equalToConstant: 30),
            key.heightAnchor.constraint(equalToConstant: 30),
            content.centerXAnchor.constraint(equalTo: key.centerXAnchor),
            content.centerYAnchor.constraint(equalTo: key.centerYAnchor),
        ])
        return key
    }
}
