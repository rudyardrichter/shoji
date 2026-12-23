import Foundation

// MARK: - Session: the workspaces as shoji last saved them.
//
// A window is identified by its window-server ID and its process.

struct SavedWindow: Codable, Equatable {
    var id: UInt32
    var pid: Int32
    /// See `WindowBackend.launchTime`.
    var launched: Int64
    /// For a person who reads the file. shoji doesn't match on it.
    var app: String
    var customTitle: String?
    var stashedFrame: CGRect?
    var preFullscreenFrame: CGRect?
}

/// A window or a container. `focused` is the index of `focusedChild`.
struct SavedNode: Codable, Equatable {
    var window: SavedWindow?
    var layout: String?
    var children: [SavedNode]?
    var focused: Int?
    /// `Node.weight`. nil means 1.
    var weight: CGFloat?

    var leafNodes: [SavedNode] {
        if window != nil { return [self] }
        return (children ?? []).flatMap(\.leafNodes)
    }

    var leaves: [SavedWindow] { leafNodes.compactMap(\.window) }
}

struct SavedWorkspace: Codable, Equatable {
    var name: String
    var output: UInt32?
    var root: SavedNode
    var floating: [SavedWindow]
    var fullscreen: UInt32?
    var focusedFloating: UInt32?
    var floatingHasFocus: Bool
}

struct SavedOutput: Codable, Equatable {
    var id: UInt32
    var name: String
    /// The name of the workspace that the display shows.
    var visible: String
}

struct SessionState: Codable, Equatable {
    static let currentVersion = 1
    var version = SessionState.currentVersion
    var outputs: [SavedOutput]
    var focusedOutput: UInt32
    var previousWorkspace: String?
    var workspaces: [SavedWorkspace]

    var windows: [SavedWindow] {
        workspaces.flatMap { $0.root.leaves + $0.floating }
    }
}

enum SessionStore {
    static let path = StateFile.path("session.json")

    static func load(from path: String = SessionStore.path) -> SessionState? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        guard let state = try? JSONDecoder().decode(SessionState.self, from: data),
              state.version == SessionState.currentVersion else {
            log("ignoring the session at \(path): shoji cannot read it")
            return nil
        }
        return state
    }

    static func save(_ state: SessionState, to path: String = SessionStore.path) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        StateFile.write(data, to: path)
    }
}
