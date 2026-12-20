import AppKit
import SwiftUI

/// What the project editor sheet is doing.
enum ProjectEditorRequest: Identifiable {
    case create(folder: URL?)
    case edit(Project)

    var id: String {
        switch self {
        case .create: "create"
        case .edit(let project): project.id.uuidString
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var projects: [Project] = [] {
        didSet { save() }
    }
    /// Folders that group projects, kept sorted by name.
    @Published private(set) var folders: [ProjectFolder] = [] {
        didSet { saveFolders() }
    }
    @Published var selectedProjectID: UUID?
    @Published private(set) var sessions: [TerminalSession] = []
    /// Selected session tab, per project.
    @Published var selectedSessionIDs: [UUID: UUID] = [:]
    @Published var editorRequest: ProjectEditorRequest?
    @Published var isClonePresented = false
    @Published var isLinkPresented = false

    private let storeURL: URL
    private let foldersURL: URL
    private var sessionCounters: [UUID: Int] = [:]

    /// Where Claudeman keeps its data. CLAUDEMAN_DATA_DIR lets a development build use its own.
    nonisolated static let supportDirectory: URL = {
        let support = ProcessInfo.processInfo.environment["CLAUDEMAN_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Claudeman", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support
    }()

    private init() {
        let support = Self.supportDirectory
        storeURL = support.appendingPathComponent("projects.json")
        foldersURL = support.appendingPathComponent("folders.json")
        load()
        loadFolders()

        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Defer: this notification is posted synchronously from inside any defaults write,
            // which may happen while a shared object is still being initialised.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.applyPreferences()
                    RemoteAccess.shared.applySettings()
                }
            }
        }
    }

    // MARK: Preferences

    private var isDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// Pushes the current settings to the app appearance and every open terminal.
    func applyPreferences() {
        let appearance = UserDefaults.standard.appearance.nsAppearance
        if NSApp.appearance != appearance { NSApp.appearance = appearance }
        let preferences = TerminalPreferences.current(isDark: isDark)
        sessions.forEach { $0.apply(preferences) }
    }

    // MARK: Projects

    var selectedProject: Project? {
        selectedProjectID.flatMap(project(id:))
    }

    func project(id: UUID) -> Project? {
        projects.first { $0.id == id }
    }

    @discardableResult
    func addProject(name: String, path: String) -> Project {
        let project = Project(name: name, path: path)
        projects.append(project)
        selectedProjectID = project.id
        return project
    }

    func updateProject(_ project: Project) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        projects[index] = project
    }

    func removeProject(id: UUID) {
        closeAllSessions(projectID: id)
        projects.removeAll { $0.id == id }
        selectedSessionIDs[id] = nil
        sessionCounters[id] = nil
        if selectedProjectID == id { selectedProjectID = projects.first?.id }
    }

    // MARK: Folders

    func folder(id: UUID) -> ProjectFolder? {
        folders.first { $0.id == id }
    }

    /// Projects in a folder, or those in no folder when `folderID` is nil, in sidebar order.
    func projects(inFolder folderID: UUID?) -> [Project] {
        projects.filter { $0.folderID == folderID }
    }

    @discardableResult
    func createFolder(name: String, projectIDs: [UUID] = []) -> ProjectFolder {
        let folder = ProjectFolder(name: Self.folderName(name))
        folders.append(folder)
        sortFolders()
        projectIDs.forEach { moveProject(id: $0, toFolder: folder.id) }
        return folder
    }

    func renameFolder(id: UUID, to name: String) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].name = Self.folderName(name)
        sortFolders()
    }

    /// Deletes a folder. Its projects stay, outside any folder.
    func deleteFolder(id: UUID) {
        for index in projects.indices where projects[index].folderID == id {
            projects[index].folderID = nil
        }
        folders.removeAll { $0.id == id }
    }

    /// Puts a project in a folder, or takes it out when `folderID` is nil.
    func moveProject(id: UUID, toFolder folderID: UUID?) {
        guard let index = projects.firstIndex(where: { $0.id == id }),
              folderID == nil || folder(id: folderID!) != nil,
              projects[index].folderID != folderID else { return }
        projects[index].folderID = folderID
    }

    /// Reorders projects within one folder (or within those in no folder).
    func moveProjects(inFolder folderID: UUID?, from source: IndexSet, to destination: Int) {
        let slots = projects.indices.filter { projects[$0].folderID == folderID }
        var group = slots.map { projects[$0] }
        group.move(fromOffsets: source, toOffset: destination)
        var reordered = projects
        for (slot, project) in zip(slots, group) { reordered[slot] = project }
        projects = reordered
    }

    private static func folderName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Folder" : String(trimmed.prefix(100))
    }

    private func sortFolders() {
        folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func revealInFinder(_ project: Project) {
        NSWorkspace.shared.activateFileViewerSelecting([project.url])
    }

    func openInTerminal(_ project: Project) {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open([project.url], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Sessions

    func sessions(for projectID: UUID) -> [TerminalSession] {
        sessions.filter { $0.projectID == projectID }
    }

    func runningSessionCount(for projectID: UUID) -> Int {
        sessions.filter { $0.projectID == projectID && $0.isRunning }.count
    }

    var runningSessionCount: Int {
        sessions.filter(\.isRunning).count
    }

    func selectedSession(for projectID: UUID) -> TerminalSession? {
        let projectSessions = sessions(for: projectID)
        if let id = selectedSessionIDs[projectID], let session = projectSessions.first(where: { $0.id == id }) {
            return session
        }
        return projectSessions.last
    }

    @discardableResult
    func openSession(for project: Project, mode: LaunchMode, select shouldSelect: Bool = true) -> TerminalSession? {
        guard project.folderExists else { return nil }
        let session = makeSession(for: project, mode: mode)
        sessions.append(session)
        if shouldSelect {
            select(session)
        } else if selectedSessionIDs[project.id] == nil {
            selectedSessionIDs[project.id] = session.id
        }
        return session
    }

    /// Replaces a session with a fresh one in the same tab position.
    @discardableResult
    func restart(_ old: TerminalSession, mode: LaunchMode, select shouldSelect: Bool = true) -> TerminalSession? {
        guard let project = project(id: old.projectID), project.folderExists,
              let index = sessions.firstIndex(where: { $0.id == old.id }) else { return nil }
        old.terminate()
        let session = makeSession(for: project, mode: mode)
        sessions[index] = session
        if shouldSelect || selectedSessionIDs[project.id] == old.id {
            selectedSessionIDs[project.id] = session.id
        }
        if shouldSelect { selectedProjectID = project.id }
        return session
    }

    func session(id: UUID) -> TerminalSession? {
        sessions.first { $0.id == id }
    }

    func close(_ session: TerminalSession) {
        session.terminate()
        sessions.removeAll { $0.id == session.id }
        if selectedSessionIDs[session.projectID] == session.id {
            selectedSessionIDs[session.projectID] = sessions(for: session.projectID).last?.id
        }
    }

    func closeAllSessions(projectID: UUID) {
        sessions(for: projectID).forEach(close)
    }

    func select(_ session: TerminalSession) {
        selectedProjectID = session.projectID
        selectedSessionIDs[session.projectID] = session.id
    }

    private func makeSession(for project: Project, mode: LaunchMode) -> TerminalSession {
        let number = (sessionCounters[project.id] ?? 0) + 1
        sessionCounters[project.id] = number

        var touched = project
        touched.lastOpenedAt = Date()
        updateProject(touched)

        let session = TerminalSession(
            project: project,
            name: "Session \(number)",
            mode: mode,
            preferences: TerminalPreferences.current(isDark: isDark)
        )
        session.onStateChange = { [weak self] in self?.objectWillChange.send() }
        return session
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        projects = (try? decoder.decode([Project].self, from: data)) ?? []
        selectedProjectID = projects.first?.id
    }

    private func loadFolders() {
        guard let data = try? Data(contentsOf: foldersURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        folders = (try? decoder.decode([ProjectFolder].self, from: data)) ?? []
        // Projects pointing at a folder that no longer exists go back to the top level.
        let known = Set(folders.map(\.id))
        for index in projects.indices where projects[index].folderID.map({ !known.contains($0) }) == true {
            projects[index].folderID = nil
        }
    }

    private func saveFolders() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(folders) else { return }
        try? data.write(to: foldersURL, options: .atomic)
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(projects) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}
