import Foundation

// MARK: - The i3-style container tree.

enum LayoutKind: String {
    case splitH = "splith"
    case splitV = "splitv"
    case tabbed
    case stacked = "stacking"

    var isHorizontal: Bool {
        switch self {
        case .splitH, .tabbed: return true
        case .splitV, .stacked: return false
        }
    }

    var isSplit: Bool { self == .splitH || self == .splitV }

    static func split(horizontal: Bool) -> LayoutKind { horizontal ? .splitH : .splitV }
}

enum Direction: String {
    case left, right, up, down

    var isHorizontal: Bool { self == .left || self == .right }
    var delta: Int { (self == .left || self == .up) ? -1 : 1 }
}

/// Every weight that shoji computes is a multiple of this, so sums of weights
/// are exact.
let weightQuantum: CGFloat = 0x1p-20

func quantizedWeight(_ value: CGFloat) -> CGFloat {
    (value / weightQuantum).rounded() * weightQuantum
}

class Node {
    weak var parent: ContainerNode?
    /// In a split, this node's fraction of the extent is `weight` divided by
    /// the sum of the children's weights. (Not used for tabbed and stacked
    /// containers.)
    var weight: CGFloat = 1

    var root: Node {
        var node: Node = self
        while let p = node.parent { node = p }
        return node
    }
}

final class WindowNode: Node {
    /// Some apps recreate the AX element for the same OS window.
    private(set) var window: AXWindow

    func rebind(to newWindow: AXWindow) {
        window = newWindow
    }

    /// Durable window-server ID; nil when the backend can't resolve one.
    var windowID: UInt32?
    /// Set by the `rename` binding; overrides the pass-through AX title.
    var customTitle: String?
    /// Last title read from AX (so we don't need the AX API on every redraw).
    var lastKnownTitle: String = ""
    /// App's name used in `title_format` ("{app} - {title}").
    var appName: String = ""
    /// For floating windows: the frame to restore after being parked in the
    /// hidden corner (tiled windows are re-framed by the layout instead).
    var stashedFrame: CGRect?
    /// For floating windows: the frame to restore after leaving fullscreen.
    var preFullscreenFrame: CGRect?
    /// Cached minimize state, maintained from AX notifications.
    var minimized = false
    /// The display that the window is in macOS fullscreen on, where shoji can't move
    /// or resize it; nil if it isn't in macOS fullscreen.
    var nativeFullscreenDisplay: UInt32?
    /// Sweeps left in which shoji corrects the frame that the app sets at the end of
    /// the animation out of macOS fullscreen.
    var fullscreenExitSweeps = 0
    /// The display that shoji last put the window on as a tile or parked it on;
    /// nil if something else can have moved it.
    var displayID: UInt32?
    /// How often shoji has checked the size since the window changed display;
    /// nil if it doesn't have to.
    var sizeChecks: Int?
    /// For floating windows: whether it moved while the mouse button was down,
    /// until shoji has looked where the user dropped it.
    var wasDragged = false

    /// Whether the layout gives the window a frame.
    var isPlaced: Bool { !minimized && nativeFullscreenDisplay == nil }

    init(window: AXWindow) {
        self.window = window
        super.init()
        // Title, app name, etc. are filled in by the manager
    }

    var displayTitle: String {
        customTitle ?? (lastKnownTitle.isEmpty ? "(untitled)" : lastKnownTitle)
    }

    func formattedTitle(_ format: String) -> String {
        if let custom = customTitle { return custom }
        if lastKnownTitle.isEmpty { return appName.isEmpty ? "(untitled)" : appName }
        if appName.isEmpty { return lastKnownTitle }
        // avoid doubling up app titles
        if lastKnownTitle.hasSuffix(appName) || lastKnownTitle.hasPrefix(appName) {
            return lastKnownTitle
        }
        return format
            .replacingOccurrences(of: "{title}", with: lastKnownTitle)
            .replacingOccurrences(of: "{app}", with: appName)
            .replacingOccurrences(of: "%title", with: lastKnownTitle)
            .replacingOccurrences(of: "%app", with: appName)
    }
}

final class ContainerNode: Node {
    var layout: LayoutKind
    private(set) var children: [Node] = []
    private weak var lastFocused: Node?

    init(layout: LayoutKind) {
        self.layout = layout
    }

    var focusedChild: Node? {
        if let f = lastFocused, f.parent === self { return f }
        return children.first
    }

    func markFocused(_ child: Node) {
        precondition(child.parent === self)
        lastFocused = child
    }

    var totalWeight: CGFloat { children.reduce(0) { $0 + $1.weight } }

    func index(of child: Node) -> Int? {
        children.firstIndex { $0 === child }
    }

    func insert(_ node: Node, at index: Int? = nil, weight: CGFloat? = nil) {
        let isChild = node.parent === self
        node.parent?.remove(node)
        if let weight {
            node.weight = weight
        } else if !isChild {
            let sum = totalWeight
            let count = CGFloat(children.count)
            if sum != count {
                for child in children { child.weight = quantizedWeight(child.weight * count / sum) }
            }
            node.weight = 1
        }
        node.parent = self
        children.insert(node, at: min(index ?? children.count, children.count))
        if lastFocused == nil { lastFocused = node }
    }

    func remove(_ node: Node) {
        guard let i = index(of: node) else { return }
        children.remove(at: i)
        node.parent = nil
        if lastFocused === node {
            lastFocused = children.indices.contains(i) ? children[i] : children.last
        }
    }
}

// MARK: - Tree operations

func focusedLeaf(of node: Node) -> WindowNode? {
    switch node {
    case let w as WindowNode:
        return w
    case let c as ContainerNode:
        guard let child = c.focusedChild else { return nil }
        return focusedLeaf(of: child)
    default:
        return nil
    }
}

func setFocusPath(to node: Node) {
    var current = node
    while let parent = current.parent {
        parent.markFocused(current)
        current = parent
    }
}

func allLeaves(of node: Node) -> [WindowNode] {
    switch node {
    case let w as WindowNode:
        return [w]
    case let c as ContainerNode:
        return c.children.flatMap { allLeaves(of: $0) }
    default:
        return []
    }
}

/// Remove empty containers and dissolve single-child split containers,
/// starting at `container` and walking up.
func cleanupTree(startingAt container: ContainerNode, root: ContainerNode) {
    var current: ContainerNode? = container
    while let c = current, c !== root {
        guard let parent = c.parent else { break }
        if c.children.isEmpty {
            parent.remove(c)
        } else if c.children.count == 1, c.layout.isSplit {
            let child = c.children[0]
            let index = parent.index(of: c) ?? 0
            let hadFocus = parent.focusedChild === c
            parent.remove(c)
            parent.insert(child, at: index, weight: c.weight)
            if hadFocus { parent.markFocused(child) }
        }
        current = parent
    }
    if root.children.count == 1,
       let only = root.children.first as? ContainerNode,
       only.layout.isSplit {
        let grandchildren = only.children
        let focused = only.focusedChild
        root.remove(only)
        for gc in grandchildren { root.insert(gc, weight: gc.weight) }
        root.layout = only.layout
        if let focused { root.markFocused(focused) }
    }
}

// MARK: - Output

/// A display, which can have one workspace on it.
final class Output {
    let id: UInt32
    var name: String
    /// Usable area in AX coordinates.
    var frame: CGRect
    var visible: Workspace

    init(_ screen: ScreenInfo, visible: Workspace) {
        id = screen.id
        name = screen.name
        frame = screen.frame
        self.visible = visible
        visible.output = self
    }

    /// Left to right, then top to bottom.
    static func isBefore(_ a: Output, _ b: Output) -> Bool {
        (a.frame.minX, a.frame.minY) < (b.frame.minX, b.frame.minY)
    }
}

// MARK: - Workspace

final class Workspace {
    let name: String
    let root: ContainerNode
    var floating: [WindowNode] = []
    /// Output should only be nil for the tree tests
    weak var output: Output?
    var fullscreen: WindowNode?
    weak var focusedFloating: WindowNode?
    var floatingHasFocus = false

    init(name: String, layout: LayoutKind) {
        self.name = name
        self.root = ContainerNode(layout: layout)
    }

    var focusedWindow: WindowNode? {
        if floatingHasFocus, let f = focusedFloating { return f }
        return focusedLeaf(of: root) ?? focusedFloating ?? floating.first
    }

    func recordFocus(_ node: WindowNode) {
        if node.parent != nil {
            setFocusPath(to: node)
            floatingHasFocus = false
        } else {
            focusedFloating = node
            floatingHasFocus = true
        }
    }

    /// Takes a tiled or floating window off the workspace. The caller must
    /// clear `fullscreen`, unless it puts the window back.
    func remove(_ node: WindowNode) {
        if let parent = node.parent {
            parent.remove(node)
            cleanupTree(startingAt: parent, root: root)
            return
        }
        floating.removeAll { $0 === node }
        if focusedFloating === node {
            focusedFloating = nil
            floatingHasFocus = false
        }
    }

    var isEmpty: Bool {
        root.children.isEmpty && floating.isEmpty
    }

    var allWindows: [WindowNode] {
        allLeaves(of: root) + floating
    }

    var sortKey: (Int, String) {
        if let n = Int(name) { return (n, "") }
        return (Int.max, name)
    }
}
