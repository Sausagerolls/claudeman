import Foundation

/// Folders group projects. They live on the Mac, so every paired iPhone and iPad sees the same ones.
public extension RemoteAPI.Path {
    /// POST `FolderRequest` to create a folder; returns `RemoteFolder`.
    static let folders = "/api/folders"
    /// PATCH `FolderRequest` to rename; DELETE to remove (its projects move out, nothing else changes).
    static func folder(_ folderID: UUID) -> String { "/api/folders/\(folderID.uuidString)" }
    /// PUT `MoveProjectRequest` to put a project in a folder, or take it out.
    static func projectFolder(_ projectID: UUID) -> String { "/api/projects/\(projectID.uuidString)/folder" }
}

public struct RemoteFolder: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

public struct FolderRequest: Codable, Sendable {
    public var name: String
    /// Projects to move into a new folder. Ignored when renaming.
    public var projectIDs: [UUID]?

    public init(name: String, projectIDs: [UUID]? = nil) {
        self.name = name
        self.projectIDs = projectIDs
    }
}

public struct MoveProjectRequest: Codable, Sendable {
    /// `nil` takes the project out of its folder.
    public var folderID: UUID?

    public init(folderID: UUID?) {
        self.folderID = folderID
    }
}
