import Foundation

struct Project: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var path: String
    var createdAt = Date()
    var lastOpenedAt: Date?
    /// The folder this project is grouped in, if any.
    var folderID: UUID?

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    /// Path with the home directory shortened to `~`, for display.
    var displayPath: String { (path as NSString).abbreviatingWithTildeInPath }

    var folderExists: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

/// A named group of projects. Shared with paired iPhones and iPads through the remote API.
struct ProjectFolder: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var createdAt = Date()
}
