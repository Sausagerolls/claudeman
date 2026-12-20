import ClaudemanKit
import SwiftUI

/// Live state of one Mac, shared by its dashboard and the folder screens pushed on top of it.
@MainActor
final class DashboardModel: ObservableObject {
    let mac: PairedMac
    private weak var store: MacStore?

    @Published var status: StatusResponse?
    @Published var connectionError: String?
    @Published var isUnauthorized = false
    @Published var lastUpdated: Date?
    @Published var busy: Set<UUID> = []

    init(mac: PairedMac, store: MacStore) {
        self.mac = mac
        self.store = store
    }

    /// False when the Mac is too old to know about folders.
    var supportsFolders: Bool { status?.folders != nil }

    var folders: [RemoteFolder] { status?.folders ?? [] }

    func folder(id: UUID) -> RemoteFolder? { folders.first { $0.id == id } }

    /// Projects in a folder, or those in no folder when `folderID` is nil. Running ones first.
    func projects(inFolder folderID: UUID?) -> [RemoteProject] {
        let known = Set(folders.map(\.id))
        return (status?.projects ?? [])
            .filter { project in
                let effective = project.folderID.flatMap { known.contains($0) ? $0 : nil }
                return effective == folderID
            }
            .sorted { lhs, rhs in
                if (lhs.runningCount > 0) != (rhs.runningCount > 0) { return lhs.runningCount > 0 }
                return (lhs.lastOpenedAt ?? .distantPast) > (rhs.lastOpenedAt ?? .distantPast)
            }
    }

    func refresh() async {
        guard let store, let client = store.client(for: mac) else { return }
        do {
            let response = try await client.status()
            status = response
            store.learn(response.server, about: mac)
            lastUpdated = Date()
            connectionError = nil
            isUnauthorized = false
        } catch RemoteError.unauthorized {
            isUnauthorized = true
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            connectionError = error.localizedDescription
            // The Mac may have a new address, or this device may be on another network.
            if await store.reconnect(mac) { await refresh() }
        }
    }

    /// Runs an action against the Mac, then refreshes. Returns an error message if it failed.
    func perform(_ id: UUID, _ operation: @escaping (RemoteClient) async throws -> Void) async -> String? {
        guard let client = store?.client(for: mac) else { return nil }
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            try await operation(client)
            Haptics.notify(.success)
            await refresh()
            return nil
        } catch {
            Haptics.notify(.error)
            return error.localizedDescription
        }
    }
}

/// What the folder name prompt is for.
enum FolderNameRequest: Identifiable {
    case create(projectID: UUID?)
    case rename(RemoteFolder)

    var id: String {
        switch self {
        case .create(let projectID): "create-\(projectID?.uuidString ?? "")"
        case .rename(let folder): "rename-\(folder.id.uuidString)"
        }
    }

    var title: String {
        switch self {
        case .create: "New Folder"
        case .rename: "Rename Folder"
        }
    }

    var confirmTitle: String {
        switch self {
        case .create: "Create"
        case .rename: "Rename"
        }
    }
}

struct FolderRoute: Hashable {
    let id: UUID
}

struct DashboardView: View {
    @EnvironmentObject private var store: MacStore
    @Environment(\.scenePhase) private var scenePhase
    let mac: PairedMac

    @StateObject private var model: DashboardModel
    @State private var confirmRemove = false
    #if DEBUG
    /// Development aid: launch with `-openFirstSession` to jump straight into a running session.
    @State private var debugSession: RemoteSession?
    #endif

    private static let refreshInterval: Duration = .seconds(3)

    init(mac: PairedMac, store: MacStore) {
        self.mac = mac
        _model = StateObject(wrappedValue: DashboardModel(mac: mac, store: store))
    }

    var body: some View {
        ProjectListView(model: model, folderID: nil)
            .navigationTitle(mac.name)
            .navigationDestination(for: RemoteSession.self) { session in
                SessionChatView(mac: mac, session: session)
            }
            .navigationDestination(for: FolderRoute.self) { route in
                ProjectListView(model: model, folderID: route.id)
            }
            #if DEBUG
            .navigationDestination(item: $debugSession) { session in
                SessionChatView(mac: mac, session: session)
            }
            .onChange(of: model.status?.projects.count) {
                guard ProcessInfo.processInfo.arguments.contains("-openFirstSession"), debugSession == nil else { return }
                let sessions = model.status?.projects.flatMap(\.sessions) ?? []
                debugSession = sessions.first(where: \.isRunning) ?? sessions.first
            }
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Text(mac.address)
                        if let version = model.status?.server.appVersion { Text("Claudeman \(version)") }
                        Button("Forget This Computer", systemImage: "trash", role: .destructive) { confirmRemove = true }
                    } label: {
                        Label("Computer", systemImage: "ellipsis.circle")
                    }
                }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await model.refresh()
                    try? await Task.sleep(for: AppSettings.interval(Self.refreshInterval))
                }
            }
            .confirmationDialog("Forget \(mac.name)?", isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { store.remove(mac) }
            } message: {
                Text("You'll need to pair again to control this computer.")
            }
    }
}

/// The projects at the top level of a Mac (with its folders), or the projects in one folder.
private struct ProjectListView: View {
    @EnvironmentObject private var store: MacStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: DashboardModel
    let folderID: UUID?

    @State private var actionError: String?
    @State private var sessionToStop: RemoteSession?
    @State private var folderToDelete: RemoteFolder?
    @State private var folderNameRequest: FolderNameRequest?
    @State private var folderName = ""

    private var mac: PairedMac { model.mac }
    private var folder: RemoteFolder? { folderID.flatMap(model.folder(id:)) }
    private var projects: [RemoteProject] { model.projects(inFolder: folderID) }

    var body: some View {
        List {
            connectionSection

            if folderID == nil, model.supportsFolders, !model.folders.isEmpty {
                Section("Folders") {
                    ForEach(model.folders) { folder in
                        NavigationLink(value: FolderRoute(id: folder.id)) {
                            FolderRow(folder: folder, projects: model.projects(inFolder: folder.id))
                        }
                        .swipeActions(edge: .trailing) {
                            Button("Delete", systemImage: "trash", role: .destructive) { folderToDelete = folder }
                            Button("Rename", systemImage: "pencil") { askFolderName(.rename(folder)) }
                                .tint(.blue)
                        }
                        .contextMenu { folderMenu(folder) }
                    }
                }
            }

            ForEach(projects) { project in
                Section {
                    if project.sessions.isEmpty {
                        Text("No sessions").foregroundStyle(.secondary)
                    }
                    ForEach(project.sessions) { session in
                        NavigationLink(value: session) {
                            SessionRow(session: session, isBusy: model.busy.contains(session.id)) { action in
                                handle(action, session: session)
                            }
                        }
                    }
                } header: {
                    ProjectHeader(project: project, isBusy: model.busy.contains(project.id)) { mode in
                        perform(project.id) { try await $0.startSession(projectID: project.id, mode: mode) }
                    } moveMenu: {
                        if model.supportsFolders { moveMenu(for: project) }
                    }
                } footer: {
                    if !project.folderExists {
                        Text("Folder missing on the computer: \(project.path)")
                    }
                }
            }
        }
        .overlay { overlay }
        .navigationTitle(folderID == nil ? mac.name : folder?.name ?? "Folder")
        .toolbar {
            if model.supportsFolders {
                ToolbarItem(placement: .secondaryAction) {
                    if let folder {
                        Menu {
                            folderMenu(folder)
                        } label: {
                            Label("Folder", systemImage: "folder")
                        }
                    } else if folderID == nil {
                        Button("New Folder", systemImage: "folder.badge.plus") { askFolderName(.create(projectID: nil)) }
                    }
                }
            }
        }
        .refreshable { await model.refresh() }
        .confirmationDialog(
            "Stop \(sessionToStop?.name ?? "session")?",
            isPresented: Binding(get: { sessionToStop != nil }, set: { if !$0 { sessionToStop = nil } }),
            titleVisibility: .visible,
            presenting: sessionToStop
        ) { session in
            Button("Stop Session", role: .destructive) {
                perform(session.id) { try await $0.stop(sessionID: session.id) }
            }
        } message: { _ in
            Text("Claude Code will be ended on the computer. You can continue the conversation later.")
        }
        .confirmationDialog(
            "Delete “\(folderToDelete?.name ?? "")”?",
            isPresented: Binding(get: { folderToDelete != nil }, set: { if !$0 { folderToDelete = nil } }),
            titleVisibility: .visible,
            presenting: folderToDelete
        ) { folder in
            Button("Delete Folder", role: .destructive) {
                if folder.id == folderID { dismiss() }
                perform(folder.id) { try await $0.deleteFolder(id: folder.id) }
            }
        } message: { _ in
            Text("Its projects aren't removed. They move out of the folder.")
        }
        .alert(
            folderNameRequest?.title ?? "",
            isPresented: Binding(get: { folderNameRequest != nil }, set: { if !$0 { folderNameRequest = nil } }),
            presenting: folderNameRequest
        ) { request in
            TextField("Name", text: $folderName)
            Button("Cancel", role: .cancel) {}
            Button(request.confirmTitle) { commitFolderName(request) }
                .disabled(folderName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .alert("Couldn't Complete Action", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    @ViewBuilder
    private var connectionSection: some View {
        if model.isUnauthorized {
            Section {
                Label("This device was removed on the computer, or the computer was reset.", systemImage: "lock.slash")
                Button("Forget This Computer", role: .destructive) { store.remove(mac) }
            } footer: {
                Text("Forget it, then pair again from the Computers list.")
            }
        } else if let connectionError = model.connectionError {
            Section {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Can't reach \(mac.name)")
                        Text(connectionError).font(.caption).foregroundStyle(.secondary)
                        if let lastUpdated = model.lastUpdated {
                            Text("Last updated \(lastUpdated.formatted(.relative(presentation: .named)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
                }
            }
        }
    }

    @ViewBuilder
    private var overlay: some View {
        if model.status == nil && model.connectionError == nil && !model.isUnauthorized {
            ProgressView("Connecting to \(mac.name)…")
        } else if let folderID, model.status != nil {
            if model.folder(id: folderID) == nil {
                ContentUnavailableView("Folder Deleted", systemImage: "folder.badge.minus")
            } else if projects.isEmpty {
                ContentUnavailableView(
                    "Empty Folder", systemImage: "folder",
                    description: Text("To move a project here, touch and hold the ⊕ button next to its name.")
                )
            }
        } else if model.status?.projects.isEmpty == true {
            ContentUnavailableView("No Projects", systemImage: "folder", description: Text("Add a project in Claudeman on your computer."))
        }
    }

    @ViewBuilder
    private func folderMenu(_ folder: RemoteFolder) -> some View {
        Button("Rename…", systemImage: "pencil") { askFolderName(.rename(folder)) }
        Button("Delete Folder…", systemImage: "trash", role: .destructive) { folderToDelete = folder }
    }

    @ViewBuilder
    private func moveMenu(for project: RemoteProject) -> some View {
        Menu("Move to Folder", systemImage: "folder") {
            Button("New Folder…", systemImage: "folder.badge.plus") { askFolderName(.create(projectID: project.id)) }
            ForEach(model.folders) { folder in
                Button {
                    move(project, to: folder.id)
                } label: {
                    if project.folderID == folder.id {
                        Label(folder.name, systemImage: "checkmark")
                    } else {
                        Text(folder.name)
                    }
                }
            }
            if project.folderID != nil {
                Button("Remove from Folder", systemImage: "folder.badge.minus") { move(project, to: nil) }
            }
        }
    }

    private func move(_ project: RemoteProject, to folderID: UUID?) {
        perform(project.id) { try await $0.moveProject(id: project.id, toFolder: folderID) }
    }

    private func askFolderName(_ request: FolderNameRequest) {
        if case .rename(let folder) = request { folderName = folder.name } else { folderName = "" }
        folderNameRequest = request
    }

    private func commitFolderName(_ request: FolderNameRequest) {
        let name = folderName
        switch request {
        case .create(let projectID):
            perform(projectID ?? mac.id) { try await $0.createFolder(name: name, projectIDs: projectID.map { [$0] } ?? []) }
        case .rename(let folder):
            perform(folder.id) { try await $0.renameFolder(id: folder.id, to: name) }
        }
    }

    private func handle(_ action: SessionAction, session: RemoteSession) {
        switch action {
        case .restart(let mode):
            perform(session.id) { try await $0.restart(sessionID: session.id, mode: mode) }
        case .stop:
            if AppSettings.confirmStop {
                sessionToStop = session
            } else {
                perform(session.id) { try await $0.stop(sessionID: session.id) }
            }
        case .close:
            perform(session.id) { try await $0.close(sessionID: session.id) }
        }
    }

    private func perform(_ id: UUID, _ operation: @escaping (RemoteClient) async throws -> Void) {
        Task {
            if let error = await model.perform(id, operation) { actionError = error }
        }
    }
}

private struct FolderRow: View {
    let folder: RemoteFolder
    let projects: [RemoteProject]

    private var running: Int { projects.reduce(0) { $0 + $1.runningCount } }
    private var waiting: Bool { projects.contains { $0.sessions.contains { $0.pendingQuestion != nil } } }

    var body: some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name)
                    Text(projects.count == 1 ? "1 project" : "\(projects.count) projects")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "folder.fill").foregroundStyle(.tint)
            }
            Spacer()
            if waiting {
                Image(systemName: "questionmark.bubble.fill").foregroundStyle(.orange)
            }
            if running > 0 {
                Text("\(running)")
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(.green.opacity(0.25)))
                    .accessibilityLabel("\(running) running")
            }
        }
    }
}

private struct ProjectHeader<MoveMenu: View>: View {
    let project: RemoteProject
    let isBusy: Bool
    let onStart: (RemoteLaunchMode) -> Void
    @ViewBuilder let moveMenu: () -> MoveMenu

    var body: some View {
        HStack {
            Text(project.name)
            Spacer()
            if isBusy {
                ProgressView()
            } else {
                Menu {
                    ForEach(RemoteLaunchMode.allCases, id: \.self) { mode in
                        Button(mode.title, systemImage: mode.systemImage) { onStart(mode) }
                            .disabled(!project.folderExists)
                    }
                    Section { moveMenu() }
                } label: {
                    Label("Start", systemImage: "plus.circle.fill")
                        .labelStyle(.iconOnly)
                        .font(.title3)
                } primaryAction: {
                    if project.folderExists { onStart(AppSettings.defaultLaunchMode) }
                }
                .textCase(nil)
            }
        }
    }
}

enum SessionAction {
    case restart(RemoteLaunchMode)
    case stop
    case close
}

private struct SessionRow: View {
    let session: RemoteSession
    let isBusy: Bool
    let onAction: (SessionAction) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(session.pendingQuestion != nil ? Color.orange : session.isRunning ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.name).font(.body.weight(.medium))
                if !session.title.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(session.title).font(.subheadline).lineLimit(2)
                }
                if let question = session.pendingQuestion {
                    Label(question, systemImage: "questionmark.bubble.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                } else if session.isWorking == true {
                    Label("Working…", systemImage: "ellipsis")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isBusy {
                ProgressView()
            } else {
                Menu {
                    Section("Restart") {
                        ForEach(RemoteLaunchMode.allCases, id: \.self) { mode in
                            Button(mode.title, systemImage: mode.systemImage) { onAction(.restart(mode)) }
                        }
                    }
                    if session.isRunning {
                        Button("Stop", systemImage: "stop.circle", role: .destructive) { onAction(.stop) }
                    } else {
                        Button("Close Tab", systemImage: "xmark", role: .destructive) { onAction(.close) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3)
                }
            }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .leading) {
            if !session.isRunning {
                Button { onAction(.restart(.continueLast)) } label: {
                    Label("Continue", systemImage: "arrow.uturn.forward")
                }
                .tint(.green)
            }
        }
        .swipeActions(edge: .trailing) {
            if session.isRunning {
                Button { onAction(.stop) } label: { Label("Stop", systemImage: "stop.circle") }
                    .tint(.red)
            } else {
                Button(role: .destructive) { onAction(.close) } label: { Label("Close", systemImage: "xmark") }
            }
        }
    }

    private var subtitle: String {
        if session.isRunning {
            return "Running · started \(session.startedAt.formatted(.relative(presentation: .named)))"
        }
        switch session.exitCode {
        case 129, 143: return "Stopped"   // SIGHUP / SIGTERM
        case let code? where code != 0: return "Ended · exit code \(code)"
        default: return "Ended"
        }
    }
}

extension RemoteLaunchMode {
    var systemImage: String {
        switch self {
        case .new: "plus"
        case .continueLast: "arrow.uturn.forward"
        }
    }
}
