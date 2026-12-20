import ClaudemanKit
import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var linked = LinkedComputers.shared
    @State private var isLinkPresented = false
    @State private var computerPendingUnlink: LinkedComputer?
    @State private var projectPendingRemoval: Project?
    @State private var folderPendingDeletion: ProjectFolder?
    @State private var folderNameRequest: FolderNameRequest?
    @State private var folderName = ""
    /// Collapsed folder ids, comma-separated. Kept per Mac, not shared.
    @AppStorage("collapsedFolders") private var collapsedFolders = ""

    var body: some View {
        List(selection: $model.selectedProjectID) {
            let loose = model.projects(inFolder: nil)
            if !loose.isEmpty || model.folders.isEmpty {
                Section("Projects") {
                    projectRows(loose, folderID: nil)
                }
            }
            ForEach(model.folders) { folder in
                Section(isExpanded: expandedBinding(for: folder.id)) {
                    projectRows(model.projects(inFolder: folder.id), folderID: folder.id)
                } header: {
                    Label(folder.name, systemImage: "folder")
                        .contextMenu { folderMenu(for: folder) }
                }
            }
            ForEach(linked.computers) { computer in
                Section(isExpanded: expandedBinding(for: computer.id)) {
                    remoteRows(for: computer)
                } header: {
                    Label(computer.name, systemImage: "desktopcomputer")
                        .contextMenu {
                            Button("Refresh") { Task { await linked.refresh(computer.id) } }
                            Divider()
                            Button("Unlink “\(computer.name)”…", role: .destructive) { computerPendingUnlink = computer }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .dropDestination(for: URL.self) { urls, _ in
            guard let folder = urls.first(where: \.hasDirectoryPath) else { return false }
            model.editorRequest = .create(folder: folder)
            return true
        }
        .toolbar {
            ToolbarItem {
                Menu {
                    Button {
                        model.editorRequest = .create(folder: nil)
                    } label: {
                        Label("New Project from Folder…", systemImage: "folder.badge.plus")
                    }
                    Button {
                        model.isClonePresented = true
                    } label: {
                        Label("Clone from GitHub…", systemImage: "arrow.down.circle")
                    }
                    Divider()
                    Button {
                        askFolderName(.create(projectID: nil))
                    } label: {
                        Label("New Folder…", systemImage: "folder")
                    }
                    Button {
                        isLinkPresented = true
                    } label: {
                        Label("Link a Computer…", systemImage: "desktopcomputer")
                    }
                } label: {
                    Label("New Project", systemImage: "folder.badge.plus")
                } primaryAction: {
                    model.editorRequest = .create(folder: nil)
                }
                .help("New Project")
            }
        }
        .confirmationDialog(
            "Remove “\(projectPendingRemoval?.name ?? "")”?",
            isPresented: Binding(
                get: { projectPendingRemoval != nil },
                set: { if !$0 { projectPendingRemoval = nil } }
            ),
            presenting: projectPendingRemoval
        ) { project in
            Button("Remove", role: .destructive) { model.removeProject(id: project.id) }
        } message: { _ in
            Text("The project is removed from Claudeman and its sessions are ended. The folder on disk is not touched.")
        }
        .confirmationDialog(
            "Delete Folder “\(folderPendingDeletion?.name ?? "")”?",
            isPresented: Binding(
                get: { folderPendingDeletion != nil },
                set: { if !$0 { folderPendingDeletion = nil } }
            ),
            presenting: folderPendingDeletion
        ) { folder in
            Button("Delete Folder", role: .destructive) { model.deleteFolder(id: folder.id) }
        } message: { _ in
            Text("Its projects stay in Claudeman, outside any folder.")
        }
        .sheet(isPresented: $isLinkPresented) {
            LinkComputerView()
        }
        .confirmationDialog(
            "Unlink “\(computerPendingUnlink?.name ?? "")”?",
            isPresented: Binding(
                get: { computerPendingUnlink != nil },
                set: { if !$0 { computerPendingUnlink = nil } }
            ),
            presenting: computerPendingUnlink
        ) { computer in
            Button("Unlink", role: .destructive) {
                if let selected = model.selectedProjectID, linked.remoteProject(id: selected)?.computer.id == computer.id {
                    model.selectedProjectID = model.projects.first?.id
                }
                linked.unlink(computer.id)
            }
        } message: { computer in
            Text("Its projects disappear from this Mac. Nothing changes on \(computer.name). To remove this Mac there too, use Settings › Remote on \(computer.name).")
        }
        .alert(
            folderNameRequest?.title ?? "",
            isPresented: Binding(
                get: { folderNameRequest != nil },
                set: { if !$0 { folderNameRequest = nil } }
            ),
            presenting: folderNameRequest
        ) { request in
            TextField("Name", text: $folderName)
            Button("Cancel", role: .cancel) {}
            Button(request.confirmTitle) { commitFolderName(request) }
        }
    }

    @ViewBuilder
    private func projectRows(_ projects: [Project], folderID: UUID?) -> some View {
        ForEach(projects) { project in
            ProjectRow(project: project, runningCount: model.runningSessionCount(for: project.id))
                .tag(project.id)
                .contextMenu { contextMenu(for: project) }
        }
        .onMove { model.moveProjects(inFolder: folderID, from: $0, to: $1) }
    }

    @ViewBuilder
    private func remoteRows(for computer: LinkedComputer) -> some View {
        if let error = linked.errors[computer.id] {
            Label(error, systemImage: "wifi.exclamationmark")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        if let status = linked.statuses[computer.id] {
            let folders = Dictionary(uniqueKeysWithValues: (status.folders ?? []).map { ($0.id, $0.name) })
            // Projects outside folders first, then by folder name; the computer's own order within each.
            let projects = status.projects.enumerated().sorted { lhs, rhs in
                let left = lhs.element.folderID.flatMap { folders[$0] } ?? ""
                let right = rhs.element.folderID.flatMap { folders[$0] } ?? ""
                return left == right ? lhs.offset < rhs.offset : left.localizedStandardCompare(right) == .orderedAscending
            }.map(\.element)
            if projects.isEmpty {
                Text("No projects").foregroundStyle(.secondary)
            }
            ForEach(projects) { project in
                RemoteProjectRow(project: project, folderName: project.folderID.flatMap { folders[$0] })
                    .tag(project.id)
                    .contextMenu {
                        ForEach(RemoteLaunchMode.allCases, id: \.self) { mode in
                            Button(mode.title) {
                                Task {
                                    _ = try? await linked.client(for: computer.id)?.startSession(projectID: project.id, mode: mode)
                                    await linked.refresh(computer.id)
                                    model.selectedProjectID = project.id
                                }
                            }
                            .disabled(!project.folderExists)
                        }
                    }
            }
        } else if linked.errors[computer.id] == nil {
            HStack {
                ProgressView().controlSize(.small)
                Text("Connecting…").foregroundStyle(.secondary)
            }
        }
    }

    private func expandedBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { !collapsedFolders.contains(id.uuidString) },
            set: { expanded in
                var ids = Set(collapsedFolders.split(separator: ",").map(String.init))
                if expanded { ids.remove(id.uuidString) } else { ids.insert(id.uuidString) }
                // Forget folders and computers that no longer exist.
                ids.formIntersection(model.folders.map(\.id.uuidString) + linked.computers.map(\.id.uuidString))
                collapsedFolders = ids.sorted().joined(separator: ",")
            }
        )
    }

    @ViewBuilder
    private func folderMenu(for folder: ProjectFolder) -> some View {
        Button("Rename Folder…") { askFolderName(.rename(folder)) }
        Button("Delete Folder…", role: .destructive) { folderPendingDeletion = folder }
    }

    @ViewBuilder
    private func moveMenu(for project: Project) -> some View {
        Menu("Move to Folder") {
            Button("New Folder…") { askFolderName(.create(projectID: project.id)) }
            if !model.folders.isEmpty { Divider() }
            ForEach(model.folders) { folder in
                Toggle(folder.name, isOn: Binding(
                    get: { project.folderID == folder.id },
                    set: { _ in model.moveProject(id: project.id, toFolder: folder.id) }
                ))
            }
            if project.folderID != nil {
                Divider()
                Button("Remove from Folder") { model.moveProject(id: project.id, toFolder: nil) }
            }
        }
    }

    private func askFolderName(_ request: FolderNameRequest) {
        if case .rename(let folder) = request { folderName = folder.name } else { folderName = "" }
        folderNameRequest = request
    }

    private func commitFolderName(_ request: FolderNameRequest) {
        switch request {
        case .create(let projectID):
            model.createFolder(name: folderName, projectIDs: projectID.map { [$0] } ?? [])
        case .rename(let folder):
            model.renameFolder(id: folder.id, to: folderName)
        }
    }

    @ViewBuilder
    private func contextMenu(for project: Project) -> some View {
        ForEach(LaunchMode.allCases) { mode in
            Button(mode.title) { model.openSession(for: project, mode: mode) }
                .disabled(!project.folderExists)
        }
        Divider()
        moveMenu(for: project)
        Divider()
        Button("Reveal in Finder") { model.revealInFinder(project) }
        Button("Open in Terminal") { model.openInTerminal(project) }
        Divider()
        Button("Edit Project…") { model.editorRequest = .edit(project) }
        Button("Remove Project…", role: .destructive) { projectPendingRemoval = project }
    }
}

private enum FolderNameRequest: Identifiable {
    case create(projectID: UUID?)
    case rename(ProjectFolder)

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

private struct RemoteProjectRow: View {
    @AppStorage(SettingsKey.showProjectPaths) private var showPath = true
    let project: RemoteProject
    let folderName: String?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name)
                    .lineLimit(1)
                if let folderName {
                    Label(folderName, systemImage: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if showPath || !project.folderExists {
                    Text(project.path)
                        .font(.caption)
                        .foregroundStyle(project.folderExists ? Color.secondary : Color.red)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer()
            if project.sessions.contains(where: { $0.pendingQuestion != nil }) {
                Image(systemName: "questionmark.bubble.fill")
                    .foregroundStyle(.orange)
                    .help("Claude is waiting for an answer")
            }
            if project.runningCount > 0 {
                Text("\(project.runningCount)")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(.green.opacity(0.25)))
                    .help("\(project.runningCount) running session(s)")
            }
        }
        .padding(.vertical, 2)
    }
}

private struct ProjectRow: View {
    @AppStorage(SettingsKey.showProjectPaths) private var showPath = true
    let project: Project
    let runningCount: Int

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name)
                    .lineLimit(1)
                if showPath || !project.folderExists {
                    Text(project.displayPath)
                        .font(.caption)
                        .foregroundStyle(project.folderExists ? Color.secondary : Color.red)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer()
            if runningCount > 0 {
                Text("\(runningCount)")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(.green.opacity(0.25)))
                    .help("\(runningCount) running session(s)")
            }
        }
        .padding(.vertical, 2)
    }
}
