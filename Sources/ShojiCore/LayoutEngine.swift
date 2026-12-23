import AppKit

// MARK: - Layout: window frames and title bars from the tree

enum FocusState {
    case focused
    case focusedInactive
    case unfocused

    func scheme(_ config: Config) -> ColorScheme {
        switch self {
        case .focused: return config.clientFocused
        case .focusedInactive: return config.clientFocusedInactive
        case .unfocused: return config.clientUnfocused
        }
    }
}

struct BarItem {
    let title: String
    let state: FocusState
    /// Node to focus when the item is clicked.
    weak var node: Node?
}

struct BarSpec {
    /// In AX coordinates.
    var rect: CGRect
    var items: [BarItem]
    var vertical: Bool
}

struct LayoutResult {
    var frames: [(AXWindow, CGRect)] = []
    var raised: [AXWindow] = []
    var bars: [BarSpec] = []
    /// For each split container, the extent in points along its axis that
    /// it divides among its children, after the gaps are subtracted.
    var splitExtentPoints: [ObjectIdentifier: CGFloat] = [:]
}

struct LayoutEngine {
    let config: Config
    let globalFocus: WindowNode?

    func compute(workspace: Workspace, screen: CGRect) -> LayoutResult {
        var result = LayoutResult()

        let outer = config.gapsOuter + config.gapsInner
        layout(node: workspace.root, in: screen.insetBy(dx: outer, dy: outer), into: &result)

        if let full = workspace.fullscreen, !full.minimized {
            result.bars.removeAll()
            result.frames.removeAll { $0.0 == full.window }
            result.frames.append((full.window, screen))
            result.raised = [full.window]
            return result
        }

        // Floating windows keep their own frames; we only raise them.
        for floating in workspace.floating where !floating.minimized {
            result.raised.append(floating.window)
        }
        // The manager raises the focused window last.
        return result
    }

    // MARK: recursion
    //
    // Windows in inactive tabs (`visible` false) get their final frames, so
    // activating a tab doesn't move a window.

    private func layout(node: Node, in rect: CGRect, into result: inout LayoutResult,
                        visible: Bool = true) {
        switch node {
        case let leaf as WindowNode:
            if leaf.minimized { return }
            if config.drawLeafTitleBars {
                if visible {
                    let bar = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: config.titleHeight)
                    result.bars.append(BarSpec(rect: bar, items: [item(for: leaf)], vertical: false))
                }
                result.frames.append((leaf.window, rect.insetTop(by: config.titleHeight)))
            } else {
                result.frames.append((leaf.window, rect))
            }

        case let container as ContainerNode:
            let children = container.children
            guard !children.isEmpty else { return }
            switch container.layout {
            case .splitH, .splitV:
                let horizontal = container.layout == .splitH
                let gap = config.gapsInner
                let total = horizontal ? rect.width : rect.height
                let available = total - gap * CGFloat(children.count - 1)
                result.splitExtentPoints[ObjectIdentifier(container)] = available
                let origin = horizontal ? rect.minX : rect.minY
                for (child, span) in zip(children, spans(of: container, origin: origin,
                                                         available: available, gap: gap)) {
                    let childRect = horizontal
                        ? CGRect(x: span.offset, y: rect.minY, width: span.extent, height: rect.height)
                        : CGRect(x: rect.minX, y: span.offset, width: rect.width, height: span.extent)
                    layout(node: child, in: childRect, into: &result, visible: visible)
                }

            case .tabbed, .stacked:
                let vertical = container.layout == .stacked
                let barHeight = vertical ? config.titleHeight * CGFloat(children.count)
                                         : config.titleHeight
                if visible {
                    let bar = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: barHeight)
                    result.bars.append(BarSpec(
                        rect: bar,
                        items: children.map { item(for: $0) },
                        vertical: vertical))
                }
                let content = rect.insetTop(by: barHeight)
                for child in children {
                    let active = child === container.focusedChild
                    if active && visible {
                        // The active tab's windows are raised above every
                        // inactive sibling; nested containers then raise their
                        // own active tab (later raises win).
                        for leaf in allLeaves(of: child) where !leaf.minimized {
                            result.raised.append(leaf.window)
                        }
                    }
                    if let leaf = child as? WindowNode {
                        // The tab strip is this window's title bar, so the
                        // window doesn't get a bar of its own.
                        if !leaf.minimized {
                            result.frames.append((leaf.window, content))
                        }
                    } else {
                        layout(node: child, in: content, into: &result,
                               visible: visible && active)
                    }
                }
            }

        default:
            break
        }
    }

    private func spans(of container: ContainerNode, origin: CGFloat, available: CGFloat,
                       gap: CGFloat) -> [(offset: CGFloat, extent: CGFloat)] {
        let children = container.children
        if children.allSatisfy({ $0.weight == children[0].weight }) {
            let share = available / CGFloat(children.count)
            var offset = origin
            return children.map { _ in
                defer { offset += share + gap }
                return (offset, share)
            }
        }
        let weightSum = container.totalWeight
        var weightBefore: CGFloat = 0
        return children.enumerated().map { index, child in
            let start = origin + gap * CGFloat(index) + available * (weightBefore / weightSum)
            weightBefore += child.weight
            let end = origin + gap * CGFloat(index) + available * (weightBefore / weightSum)
            return (start, end - start)
        }
    }

    // MARK: bar items

    private func item(for node: Node) -> BarItem {
        BarItem(title: titleFor(node), state: focusState(of: node), node: node)
    }

    private func titleFor(_ node: Node) -> String {
        switch node {
        case let leaf as WindowNode:
            return leaf.formattedTitle(config.titleFormat)
        case let container as ContainerNode:
            let prefix = switch container.layout {
            case .splitH: "H"
            case .splitV: "V"
            case .tabbed: "T"
            case .stacked: "S"
            }
            let inner = focusedLeaf(of: container)?.displayTitle ?? ""
            return "\(prefix)[\(inner)]"
        default:
            return "?"
        }
    }

    private func focusState(of node: Node) -> FocusState {
        if let focus = globalFocus, isSelfOrAncestor(node, of: focus) {
            return .focused
        }
        if let parent = node.parent, parent.focusedChild === node {
            return .focusedInactive
        }
        return .unfocused
    }

    private func isSelfOrAncestor(_ node: Node, of leaf: WindowNode) -> Bool {
        var current: Node? = leaf
        while let c = current {
            if c === node { return true }
            current = c.parent
        }
        return false
    }
}

extension CGRect {
    /// Removes `amount` from the top (the minY side in AX coordinates). If
    /// `amount` is more than the height, the result is the bottom edge.
    func insetTop(by amount: CGFloat) -> CGRect {
        let cut = min(max(0, amount), height)
        return CGRect(x: minX, y: minY + cut, width: width, height: height - cut)
    }
}
