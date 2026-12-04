import SwiftUI

struct CompactFileShelfView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: ShelfStore
    let palette: ShelfPalette

    private var pullProgress: CGFloat {
        min(max(store.dismissGestureProgress, 0), 1)
    }

    private var fadeProgress: CGFloat {
        min(max((pullProgress - 0.66) / 0.34, 0), 1)
    }

    var body: some View {
        ZStack {
            fileStack
                .frame(width: 92, height: 94)
                .position(x: 99, y: 95)
                .offset(y: 55 * pullProgress)
                .scaleEffect(1 - 0.14 * fadeProgress, anchor: .bottom)
                .opacity(store.isDraggingOut ? 0 : 1 - fadeProgress)

            itemChip
                .position(x: 99, y: 173)
                .opacity(store.isDraggingOut ? 0 : 1 - min(max((pullProgress - 0.82) / 0.18, 0), 1))
                .allowsHitTesting(!store.isDraggingOut)
        }
        .allowsHitTesting(!store.isDismissGestureActive && !store.isPullClearing)
        .animation(
            reduceMotion || store.isDismissGestureActive
                ? nil
                : .smooth(duration: 0.18),
            value: pullProgress
        )
    }

    private var fileStack: some View {
        ZStack {
            ForEach(Array(store.visibleItems.enumerated()).reversed(), id: \.element.id) { index, item in
                Image(nsImage: item.image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 76, height: 76)
                    .clipShape(.rect(cornerRadius: item.isThumbnail ? 11 : 0))
                    .shadow(color: .black.opacity(0.18), radius: 3, y: 3)
                    .rotationEffect(.degrees(index == 1 ? -7 : (index == 2 ? 7 : 0)), anchor: .bottom)
                    .offset(x: index == 1 ? -9 : (index == 2 ? 9 : 0), y: index == 0 ? 0 : (index == 1 ? 2 : 3))
                    .zIndex(Double(3 - index))
                    .allowsHitTesting(false)
            }
        }
        .frame(width: 92, height: 94)
        .contentShape(Rectangle())
    }

    private var itemChip: some View {
        Button {
            store.toggleExpanded()
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 5, height: 5)
                if store.items.count == 1 && store.shelfName.isEmpty {
                    MarqueeFileName(
                        text: store.summary, width: 81, color: palette.ink,
                        reduceMotion: reduceMotion, renameRequest: store.inlineRenameRequest,
                        onCommit: commitRename, onEditingChanged: { store.isRenamingInline = $0 }
                    )
                } else if !store.shelfName.isEmpty {
                    MarqueeFileName(
                        text: store.compactTitle, width: 78, color: palette.ink,
                        reduceMotion: reduceMotion, renameRequest: store.inlineRenameRequest,
                        onCommit: commitRename, onEditingChanged: { store.isRenamingInline = $0 }
                    )
                } else {
                    Text(store.summary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if store.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(palette.accent)
                }
                if store.items.count > 1 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 10)
            .frame(minWidth: store.items.count > 1 ? 52 : nil, minHeight: 28, maxHeight: 28)
            .fixedSize(horizontal: true, vertical: false)
            .background(palette.control, in: Capsule())
            .overlay(Capsule().stroke(palette.edge, lineWidth: 1))
            .shadow(color: .white.opacity(0.22), radius: 0, y: 1)
        }
        .buttonStyle(.plain)
        .shelfFocusRing(Capsule(), color: palette.accent)
        .disabled(store.items.count <= 1)
        .dropPointHelp("\(store.displayTitle) · \(store.summary)")
        .nativeShelfAction(
            chipNativeLabel,
            // Keep the surface enabled even for a one-file shelf so the double
            // click can reach the rename callback; the expand action no-ops.
            enabled: !store.isDraggingOut,
            doubleClick: { beginRename() },
            action: store.toggleExpanded
        )
    }

    private var chipNativeLabel: String {
        if store.items.count == 1, store.shelfName.isEmpty { return "双击重命名文件" }
        if !store.shelfName.isEmpty { return "双击重命名文件架" }
        return "展开文件列表"
    }

    /// Double-click turns the visible name chip itself into a text field.
    /// A single file renames the file on disk; a named shelf renames the shelf.
    private func beginRename() {
        if store.items.count > 1, store.shelfName.isEmpty {
            store.promptRenameShelf()
        } else {
            store.inlineRenameRequest += 1
        }
    }

    private func commitRename(_ newName: String) {
        if store.items.count == 1, store.shelfName.isEmpty, let item = store.items.first {
            store.renameWithFeedback(item, to: newName)
        } else {
            store.renameShelf(to: newName)
        }
    }
}

/// Reveals a long file name without re-evaluating SwiftUI on every frame.
///
/// The scroll is two copies of the name inside one Core Animation layer: when
/// the first copy leaves, the second is already exactly where it started, so
/// the loop is seamless (no pause, no rewind). AppKit's drag session shares
/// this main thread, so the animation lives entirely on the render server.
///
/// Double-clicking the chip reuses the first label as an inline editor: its
/// text is selected in place, Return or losing focus saves, Escape cancels.
private struct MarqueeFileName: View {
    let text: String
    let width: CGFloat
    let color: Color
    let reduceMotion: Bool
    let renameRequest: Int
    let onCommit: (String) -> Void
    let onEditingChanged: (Bool) -> Void

    var body: some View {
        MarqueeLabel(
            text: text,
            width: width,
            color: color,
            reduceMotion: reduceMotion,
            renameRequest: renameRequest,
            onCommit: onCommit,
            onEditingChanged: onEditingChanged
        )
        // Keep the slot fixed: the AppKit content is wider than the chip while
        // it scrolls or is edited, so clip here instead of spilling into the row.
        .frame(width: width, height: 19, alignment: .leading)
        .clipped()
    }
}

private struct MarqueeLabel: NSViewRepresentable {
    let text: String
    let width: CGFloat
    let color: Color
    let reduceMotion: Bool
    let renameRequest: Int
    let onCommit: (String) -> Void
    let onEditingChanged: (Bool) -> Void

    func makeNSView(context: Context) -> MarqueeLabelHostView {
        let view = MarqueeLabelHostView()
        view.handledRenameRequest = renameRequest
        view.onCommit = onCommit
        view.onEditingChanged = onEditingChanged
        view.configure(text: text, width: width, color: NSColor(color), reduceMotion: reduceMotion)
        return view
    }

    func updateNSView(_ nsView: MarqueeLabelHostView, context: Context) {
        nsView.onCommit = onCommit
        nsView.onEditingChanged = onEditingChanged
        nsView.configure(text: text, width: width, color: NSColor(color), reduceMotion: reduceMotion)
        nsView.applyRenameRequest(renameRequest)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: MarqueeLabelHostView,
        context: Context
    ) -> CGSize? {
        CGSize(width: width, height: nsView.contentHeight)
    }
}

/// Geometry of the seamless loop, shared with the regression test.
struct MarqueeMotion {
    static let gap: CGFloat = 24
    /// Points per second. Slow enough to read, fast enough to never feel stuck.
    static let speed: CGFloat = 36

    /// Distance the two-copy strip travels per cycle, or nil when it fits.
    static func travel(forTextWidth textWidth: CGFloat, availableWidth: CGFloat) -> CGFloat? {
        guard textWidth > availableWidth + 2 else { return nil }
        return textWidth + gap
    }

    static func duration(forTravel travel: CGFloat) -> TimeInterval {
        max(0.4, Double(travel / speed))
    }
}

@MainActor
final class MarqueeLabelHostView: NSView, NSTextFieldDelegate {
    static let font: NSFont = {
        let base = NSFont.systemFont(ofSize: 12, weight: .medium)
        guard let descriptor = base.fontDescriptor.withDesign(.rounded),
              let rounded = NSFont(descriptor: descriptor, size: 12) else { return base }
        return rounded
    }()

    private final class Strip: NSView {
        override var isFlipped: Bool { true }
    }

    /// Set by the representable so a newly created view does not start editing.
    var handledRenameRequest = 0
    var onCommit: ((String) -> Void)?
    var onEditingChanged: ((Bool) -> Void)?

    private let strip = Strip()
    private let label = NSTextField(labelWithString: "")
    private let duplicate = NSTextField(labelWithString: "")
    private var availableWidth: CGFloat = 0
    private var textWidth: CGFloat = 0
    private var reduceMotion = false
    private var animationKey = ""
    private var isEditingName = false
    private var displayText = ""
    private var editingKeyMonitor: Any?
    private var resignObserver: NSObjectProtocol?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var contentHeight: CGFloat {
        // Use the font's design box: the last "g" in names like "x.png" dips
        // below ascender-descender and was clipped by the old 15 pt slot.
        let metrics = Self.font.ascender - Self.font.descender + Self.font.leading
        return ceil(max(metrics, Self.font.boundingRectForFont.height)) + 2
    }

    override func makeBackingLayer() -> CALayer {
        let layer = CALayer()
        layer.masksToBounds = true
        return layer
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        strip.wantsLayer = true
        addSubview(strip)
        configureField(label)
        configureField(duplicate)
        duplicate.setAccessibilityElement(false)
        strip.addSubview(label)
        strip.addSubview(duplicate)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    private func configureField(_ field: NSTextField) {
        field.isEditable = false
        field.isSelectable = false
        field.isBezeled = false
        field.drawsBackground = false
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        field.alignment = .left
        field.font = Self.font
        field.focusRingType = .none
        field.wantsLayer = true
        field.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(text: String, width: CGFloat, color: NSColor, reduceMotion: Bool) {
        label.textColor = color
        duplicate.textColor = color
        let geometryChanged = text != label.stringValue
            || width != availableWidth
            || reduceMotion != self.reduceMotion
        availableWidth = width
        self.reduceMotion = reduceMotion
        guard !isEditingName else { return }
        label.stringValue = text
        duplicate.stringValue = text
        setAccessibilityLabel(text)
        if geometryChanged {
            textWidth = ceil(label.sizeThatFits(
                NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            ).width)
            needsLayout = true
            updateMarquee()
        }
    }

    func applyRenameRequest(_ request: Int) {
        guard request != handledRenameRequest else { return }
        handledRenameRequest = request
        // Let the current SwiftUI update finish before taking first responder.
        DispatchQueue.main.async { [weak self] in
            self?.beginEditing()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if !isEditingName { updateMarquee() }
    }

    override func layout() {
        super.layout()
        let height = contentHeight
        let y = max(0, (bounds.height - height) / 2)
        if isEditingName {
            strip.frame = NSRect(x: 0, y: 0, width: max(bounds.width, 1), height: bounds.height)
            label.frame = NSRect(x: 0, y: y, width: max(availableWidth, 32), height: height)
            duplicate.isHidden = true
        } else {
            let travel = MarqueeMotion.travel(forTextWidth: textWidth, availableWidth: availableWidth)
            let scrolling = travel != nil && !reduceMotion
            let stripWidth = scrolling ? textWidth + MarqueeMotion.gap + textWidth : max(bounds.width, textWidth)
            strip.frame = NSRect(x: 0, y: 0, width: max(stripWidth, bounds.width), height: bounds.height)
            label.frame = NSRect(x: 0, y: y, width: max(textWidth, 1), height: height)
            duplicate.frame = NSRect(
                x: textWidth + MarqueeMotion.gap, y: y, width: max(textWidth, 1), height: height
            )
            duplicate.isHidden = !scrolling
        }
        if !isEditingName { updateMarquee() }
    }

    // MARK: - Inline rename

    private func beginEditing() {
        guard !isEditingName, window != nil, textWidth > 0 else { return }
        isEditingName = true
        onEditingChanged?(true)
        displayText = label.stringValue
        strip.layer?.removeAnimation(forKey: "marquee")
        animationKey = ""
        duplicate.isHidden = true
        label.isEditable = true
        label.isSelectable = true
        label.cell?.wraps = false
        label.cell?.isScrollable = true
        needsLayout = true
        layoutSubtreeIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(label)
        label.currentEditor()?.selectAll(nil)
        // Escape is not forwarded by every field editor; watch it while the
        // shelf owns the keyboard so cancel always works.
        if editingKeyMonitor == nil {
            editingKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isEditingName else { return event }
                guard event.keyCode == 53 else { return event }
                self.finishEditing(commit: false)
                return nil
            }
        }
        // Leaving the shelf (switching apps, clicking another window) counts
        // as losing focus and saves, matching the inline-edit promise.
        if resignObserver == nil, let window {
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.finishEditing(commit: true) }
            }
        }
    }

    private func finishEditing(commit: Bool) {
        guard isEditingName else { return }
        isEditingName = false
        if let editingKeyMonitor {
            NSEvent.removeMonitor(editingKeyMonitor)
            self.editingKeyMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        onEditingChanged?(false)
        // The field editor owns the typed text until it resigns.
        let typed = label.currentEditor()?.string
        if !commit { label.abortEditing() }
        if label.currentEditor() != nil {
            window?.makeFirstResponder(nil)
        }
        let value = commit ? (typed ?? label.stringValue) : displayText
        AppDiagnostics.record("inline-rename-end", category: "Window", fields: [
            "commit": String(commit),
            "changed": String(value != displayText)
        ])
        label.isEditable = false
        label.isSelectable = false
        label.stringValue = displayText
        duplicate.stringValue = displayText
        animationKey = ""
        needsLayout = true
        layoutSubtreeIfNeeded()
        updateMarquee()
        if commit { onCommit?(value) }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard isEditingName else { return }
        let movement = (obj.userInfo?["NSTextMovement"] as? Int)
            .flatMap(NSTextMovement.init(rawValue:))
        finishEditing(commit: movement != .cancel)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            finishEditing(commit: true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            finishEditing(commit: false)
            return true
        default:
            return false
        }
    }

    private func updateMarquee() {
        guard !isEditingName, let layer = strip.layer else { return }
        let travel = reduceMotion ? nil : MarqueeMotion.travel(
            forTextWidth: textWidth, availableWidth: availableWidth
        )
        let key = "\(label.stringValue)|\(travel ?? 0)|\(reduceMotion)"
        let running = layer.animation(forKey: "marquee") != nil
        if key == animationKey, running == (travel != nil) { return }
        animationKey = key
        layer.removeAnimation(forKey: "marquee")
        guard let travel else { return }
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = 0
        animation.toValue = -travel
        animation.duration = MarqueeMotion.duration(forTravel: travel)
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: "marquee")
    }
}
