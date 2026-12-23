import AppKit

// MARK: - i3-style title bars, drawn as overlay panels.

final class BarView: NSView {
    var spec: BarSpec
    var config: Config
    var onClick: ((Node) -> Void)?

    init(spec: BarSpec, config: Config) {
        self.spec = spec
        self.config = config
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override var isFlipped: Bool { true }

    func itemRect(_ index: Int) -> CGRect {
        let count = CGFloat(spec.items.count)
        if spec.vertical {
            let h = bounds.height / count
            return CGRect(x: 0, y: CGFloat(index) * h, width: bounds.width, height: h)
        } else {
            let w = bounds.width / count
            return CGRect(x: CGFloat(index) * w, y: 0, width: w, height: bounds.height)
        }
    }

    func textRect(_ index: Int) -> CGRect {
        let rect = itemRect(index)
        let font = config.font
        let textHeight = font.ascender - font.descender
        return CGRect(
            x: rect.minX + 6,
            y: rect.minY + (rect.height - textHeight) / 2,
            width: rect.width - 12,
            height: textHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        let font = config.font
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        for (i, item) in spec.items.enumerated() {
            let rect = itemRect(i)
            let scheme = item.state.scheme(config)

            scheme.background.setFill()
            rect.fill()
            scheme.border.setStroke()
            let borderPath = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5))
            borderPath.lineWidth = 1
            borderPath.stroke()

            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: scheme.text,
                .paragraphStyle: paragraph,
            ]
            (item.title as NSString).draw(in: textRect(i), withAttributes: attributes)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        for (i, item) in spec.items.enumerated() where itemRect(i).contains(point) {
            if let node = item.node { onClick?(node) }
            return
        }
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - Title editing

/// A borderless one-line field in the colors of a title bar.
private func makeTitleField(_ title: String, frame: CGRect, scheme: ColorScheme, font: NSFont,
                            delegate: NSTextFieldDelegate) -> NSTextField {
    let field = NSTextField(string: title)
    field.frame = frame
    field.font = font
    field.isBordered = false
    field.focusRingType = .none
    field.backgroundColor = scheme.background
    field.textColor = scheme.text
    field.delegate = delegate
    return field
}

/// Return ends an edit with the field's text, and Escape with nil. Returns
/// false for any other key command, which the field then handles.
private func endsEdit(_ selector: Selector, of field: NSTextField?, finish: (String?) -> Void) -> Bool {
    switch selector {
    case #selector(NSResponder.insertNewline(_:)): finish(field?.stringValue)
    case #selector(NSResponder.cancelOperation(_:)): finish(nil)
    default: return false
    }
    return true
}

// MARK: - Title bar panels

final class TitleBarManager: NSObject, NSTextFieldDelegate {
    private var panels: [KeyablePanel] = []
    var onClickNode: ((Node) -> Void)?

    private var renameField: NSTextField?
    private var renameCompletion: ((String?) -> Void)?
    var isRenaming: Bool { renameField != nil }

    private func makePanel() -> KeyablePanel {
        let panel = KeyablePanel(contentRect: .zero,
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered,
                                 defer: true)
        panel.level = .floating
        panel.hasShadow = false
        panel.isOpaque = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = false
        return panel
    }

    func update(bars: [BarSpec], config: Config) {
        guard !isRenaming else { return }
        while panels.count < bars.count { panels.append(makePanel()) }
        for (panel, spec) in zip(panels, bars) {
            let view = BarView(spec: spec, config: config)
            view.onClick = onClickNode
            panel.contentView = view
            panel.setFrame(axToCocoa(spec.rect), display: true)
            panel.orderFrontRegardless()
        }
        for panel in panels.dropFirst(bars.count) {
            panel.orderOut(nil)
        }
    }

    func hideAll() {
        for panel in panels { panel.orderOut(nil) }
    }

    // MARK: inline rename

    /// Turn `node`'s bar item into a text field, in place. Returns false if
    /// a rename is already open or no visible bar shows this node.
    func beginRename(for node: Node, initial: String, config: Config,
                     completion: @escaping (String?) -> Void) -> Bool {
        guard !isRenaming else { return false }
        for panel in panels where panel.isVisible {
            guard let view = panel.contentView as? BarView else { continue }
            for (i, item) in view.spec.items.enumerated() where item.node === node {
                // A text field draws text at the top of its frame, 2pt in
                // from the left (the field editor's line fragment padding).
                let text = view.textRect(i)
                let lineHeight = NSLayoutManager().defaultLineHeight(for: config.font)
                let rect = CGRect(x: text.minX - 2, y: text.minY,
                                  width: text.width + 4, height: lineHeight)
                let field = makeTitleField(initial, frame: rect, scheme: item.state.scheme(config),
                                           font: config.font, delegate: self)
                view.addSubview(field)
                renameField = field
                renameCompletion = completion
                panel.makeKeyAndOrderFront(nil)
                panel.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
                return true
            }
        }
        return false
    }

    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy selector: Selector) -> Bool {
        endsEdit(selector, of: renameField, finish: finishRename)
    }

    /// Clicking elsewhere ends the edit without applying.
    func controlTextDidEndEditing(_ notification: Notification) {
        finishRename(with: nil)
    }

    private func finishRename(with result: String?) {
        guard let field = renameField else { return }
        let completion = renameCompletion
        renameField = nil
        renameCompletion = nil
        field.window?.makeFirstResponder(nil)
        field.removeFromSuperview()
        completion?(result)
    }
}

// MARK: - Rename prompt (shoji extension)

final class RenamePrompt: NSObject, NSTextFieldDelegate {
    private var panel: NSPanel?
    private var field: NSTextField?
    private var completion: ((String?) -> Void)?

    var isOpen: Bool { panel != nil }

    /// Show a one-line input over the given window rect (AX coordinates).
    /// Completion receives the new title, "" to clear, or nil on cancel.
    func show(over windowRect: CGRect, initial: String, config: Config,
              completion: @escaping (String?) -> Void) {
        finish(with: nil)
        self.completion = completion

        let width = min(420, windowRect.width - 20)
        let height: CGFloat = 30
        let rect = CGRect(x: windowRect.midX - width / 2,
                          y: windowRect.minY + 60,
                          width: width, height: height)

        let panel = KeyablePanel(contentRect: axToCocoa(rect),
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered,
                                 defer: false)
        panel.level = .modalPanel
        panel.isOpaque = true
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = config.clientFocused.background

        let field = makeTitleField(initial, frame: CGRect(x: 4, y: 4, width: width - 8, height: height - 8),
                                   scheme: config.clientFocused, font: config.font, delegate: self)
        panel.contentView?.addSubview(field)

        self.panel = panel
        self.field = field
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy selector: Selector) -> Bool {
        endsEdit(selector, of: field, finish: finish)
    }

    private func finish(with result: String?) {
        guard let panel else { return }
        let done = completion
        completion = nil
        field = nil
        self.panel = nil
        panel.orderOut(nil)
        done?(result)
    }
}
