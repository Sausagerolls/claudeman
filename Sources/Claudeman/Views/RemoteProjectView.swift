import ClaudemanKit
import SwiftUI

/// A project on a linked computer: its session tabs, and the conversation of the selected one.
struct RemoteProjectView: View {
    @ObservedObject private var linked = LinkedComputers.shared
    let computer: LinkedComputer
    let projectID: UUID

    @State private var selectedSessionID: UUID?
    @State private var sessionToStop: RemoteSession?
    @State private var actionError: String?
    @State private var isStarting = false

    private var project: RemoteProject? {
        linked.statuses[computer.id]?.projects.first { $0.id == projectID }
    }

    var body: some View {
        Group {
            if let project {
                content(project)
            } else {
                ContentUnavailableView("Project Not Found", systemImage: "questionmark.folder",
                                       description: Text("It may have been removed on \(computer.name)."))
            }
        }
        .navigationTitle(project?.name ?? "Project")
        .navigationSubtitle("\(computer.name) · \(project?.path ?? "")")
        .alert("Couldn't Complete Action", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
        .alert("Stop this session?", isPresented: Binding(get: { sessionToStop != nil }, set: { if !$0 { sessionToStop = nil } }),
               presenting: sessionToStop) { session in
            Button("Stop Session", role: .destructive) { perform { try await $0.stop(sessionID: session.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Claude Code will be ended on \(computer.name). You can continue the conversation later.")
        }
    }

    @ViewBuilder
    private func content(_ project: RemoteProject) -> some View {
        let selected = project.sessions.first { $0.id == selectedSessionID } ?? project.sessions.last
        VStack(spacing: 0) {
            if let error = linked.errors[computer.id] {
                HStack {
                    Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
                    Text("Can't reach \(computer.name): \(error)").lineLimit(2)
                    Spacer()
                }
                .padding(10)
                .background(.orange.opacity(0.12))
            }
            if !project.sessions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(project.sessions) { session in
                            RemoteSessionTab(session: session, isSelected: session.id == selected?.id) {
                                selectedSessionID = session.id
                            } onClose: {
                                if session.isRunning {
                                    if UserDefaults.standard.confirmCloseRunning { sessionToStop = session } else {
                                        perform { try await $0.stop(sessionID: session.id) }
                                    }
                                } else {
                                    perform { try await $0.close(sessionID: session.id) }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .background(.bar)
                Divider()
            }
            if let selected, let client = linked.client(for: computer.id) {
                RemoteChatView(client: client, computerName: computer.name, initialSession: selected) { newID in
                    selectedSessionID = newID
                }
                .id(selected.id)
            } else {
                ContentUnavailableView {
                    Label("No Sessions", systemImage: "terminal")
                } description: {
                    Text("Start Claude Code on \(computer.name) in \(project.path)")
                } actions: {
                    HStack {
                        ForEach(RemoteLaunchMode.allCases, id: \.self) { mode in
                            Button(mode.title) { start(mode) }
                                .controlSize(.large)
                        }
                    }
                    .disabled(!project.folderExists || isStarting)
                }
            }
        }
        .toolbar {
            ToolbarItem {
                Menu {
                    ForEach(RemoteLaunchMode.allCases, id: \.self) { mode in
                        Button(mode.title) { start(mode) }
                    }
                } label: {
                    Label("New Session", systemImage: "plus")
                } primaryAction: {
                    start(.new)
                }
                .disabled(!project.folderExists || isStarting)
                .help("New Claude Code session on \(computer.name)")
            }
        }
    }

    private func start(_ mode: RemoteLaunchMode) {
        isStarting = true
        Task {
            defer { isStarting = false }
            guard let client = linked.client(for: computer.id) else { return }
            do {
                let response = try await client.startSession(projectID: projectID, mode: mode)
                await linked.refresh(computer.id)
                selectedSessionID = response.session.id
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func perform(_ operation: @escaping (RemoteClient) async throws -> Void) {
        Task {
            guard let client = linked.client(for: computer.id) else { return }
            do {
                try await operation(client)
                await linked.refresh(computer.id)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}

private struct RemoteSessionTab: View {
    let session: RemoteSession
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(session.pendingQuestion != nil ? Color.orange : session.isRunning ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 7, height: 7)
            Text(label)
                .lineLimit(1)
                .frame(maxWidth: 220, alignment: .leading)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .opacity(isHovering || isSelected ? 1 : 0)
            .help(session.isRunning ? "Stop Session" : "Close Session")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : (isHovering ? Color.primary.opacity(0.06) : .clear))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { isHovering = $0 }
        .help(session.title.isEmpty ? session.name : session.title)
    }

    private var label: String {
        let title = session.title.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? session.name : "\(session.name) · \(title)"
    }
}

/// The conversation in a session on a linked computer, read from its transcript, with a box to
/// send messages, cards for Claude's questions and a view of its terminal screen.
struct RemoteChatView: View {
    let client: RemoteClient
    let computerName: String
    let initialSession: RemoteSession
    /// Called with the replacement session's id after a restart.
    var onRestart: (UUID) -> Void = { _ in }

    @State private var session: RemoteSession?
    @State private var messages: [ChatMessage] = []
    @State private var cursor: Int?
    @State private var hasTranscript = true
    @State private var screen: ScreenSnapshot?
    @State private var prompt: PendingPrompt?
    @State private var activity: SessionActivity?
    @State private var error: String?
    @State private var draft = ""
    @State private var isSending = false
    @State private var showTerminal = false
    @State private var customAnswer = ""

    private var current: RemoteSession { session ?? initialSession }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if !hasTranscript {
                            Text("Waiting for Claude Code to start…").foregroundStyle(.secondary)
                        }
                        ForEach(messages) { message in
                            RemoteMessageRow(message: message)
                        }
                        if activity?.isWorking == true {
                            Label(activity?.label ?? "Working…", systemImage: "ellipsis")
                                .foregroundStyle(.secondary)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(16)
                    .textSelection(.enabled)
                }
                .onChange(of: messages.count) { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: activity?.isWorking) { proxy.scrollTo("bottom", anchor: .bottom) }
            }

            if let prompt { promptCard(prompt) }
            if showTerminal, let screen { terminal(screen) }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal).padding(.top, 4)
            }
            Divider()
            if current.isRunning { composer } else { endedBar }
        }
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    // MARK: Pieces

    private var composer: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                keyButton("Esc", .escape)
                keyButton("↑", .up)
                keyButton("↓", .down)
                keyButton("Enter", .enter)
                keyButton("⇧Tab", .shiftTab)
                keyButton("⌃C", .ctrlC)
                Spacer()
                Toggle(isOn: $showTerminal) { Label("Terminal", systemImage: "terminal") }
                    .toggleStyle(.button)
                    .controlSize(.small)
            }
            HStack(alignment: .bottom) {
                TextField("Message Claude on \(computerName)", text: $draft, axis: .vertical)
                    .lineLimit(1...8)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                Button(action: send) {
                    if isSending { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending)
                .help("Send (⌘Return)")
            }
        }
        .padding(10)
    }

    private var endedBar: some View {
        HStack {
            Text("This session has ended.").foregroundStyle(.secondary)
            Spacer()
            Button("Continue Conversation") { restart(.continueLast) }
            Button("New Session") { restart(.new) }
        }
        .padding(10)
    }

    private func keyButton(_ title: String, _ key: TerminalKey) -> some View {
        Button(title) { press(key) }
            .controlSize(.small)
            .font(.caption.monospaced())
    }

    private func terminal(_ screen: ScreenSnapshot) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(screen.lines.joined(separator: "\n"))
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 220)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .top) { Divider() }
    }

    private func promptCard(_ prompt: PendingPrompt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = prompt.title { Text(title).font(.headline) }
            if let detail = prompt.detail { Text(detail).foregroundStyle(.secondary) }
            if let code = prompt.code {
                Text(code)
                    .font(.system(size: 11, design: .monospaced))
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                    .lineLimit(12)
            }
            Text(prompt.question).font(.body.weight(.medium))
            ForEach(prompt.options, id: \.index) { option in
                if option.acceptsText {
                    HStack {
                        TextField(option.label, text: $customAnswer)
                            .textFieldStyle(.roundedBorder)
                        Button("Send") { answer(option, text: customAnswer, in: prompt) }
                            .disabled(customAnswer.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } else {
                    Button {
                        answer(option, text: nil, in: prompt)
                    } label: {
                        HStack {
                            if let checked = option.isChecked {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.number.map { "\($0). \(option.label)" } ?? option.label)
                                if let detail = option.detail {
                                    Text(detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .controlSize(.large)
                    .buttonStyle(.bordered)
                    .tint(option.isHighlighted ? .accentColor : (option.isSecondary ? .secondary : nil))
                }
            }
        }
        .padding(12)
        .background(.orange.opacity(0.08))
        .overlay(alignment: .top) { Divider() }
    }

    // MARK: Actions

    private func refresh() async {
        do {
            let response = try await client.chat(sessionID: initialSession.id, after: cursor)
            if response.reset || cursor == nil {
                messages = response.messages
            } else {
                let known = Set(messages.map(\.id))
                messages += response.messages.filter { !known.contains($0.id) }
            }
            cursor = response.cursor
            session = response.session
            hasTranscript = response.hasTranscript
            screen = response.screen
            if response.prompt?.id != prompt?.id { customAnswer = "" }
            prompt = response.prompt
            activity = response.activity
            error = nil
        } catch is CancellationError {
        } catch let urlError as URLError where urlError.code == .cancelled {
        } catch RemoteError.server(let message, status: 404) {
            error = message
            session?.isRunning = false
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }
        isSending = true
        Task {
            defer { isSending = false }
            do {
                try await client.input(sessionID: initialSession.id, InputRequest(text: text, submit: true))
                draft = ""
                await refresh()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func press(_ key: TerminalKey) {
        Task {
            do {
                try await client.input(sessionID: initialSession.id, InputRequest(keys: [key]))
                await refresh()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func answer(_ option: PendingPrompt.Option, text: String?, in prompt: PendingPrompt) {
        Task {
            do {
                try await client.answer(sessionID: initialSession.id, AnswerRequest(promptID: prompt.id, optionIndex: option.index, text: text))
                await refresh()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func restart(_ mode: RemoteLaunchMode) {
        Task {
            do {
                let response = try await client.restart(sessionID: initialSession.id, mode: mode)
                await LinkedComputers.shared.refreshAll()
                onRestart(response.session.id)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct RemoteMessageRow: View {
    let message: ChatMessage

    var body: some View {
        switch message.kind {
        case .user:
            HStack {
                Spacer(minLength: 80)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(message.text)
                    if message.imageCount > 0 {
                        Label(message.imageCount == 1 ? "1 image" : "\(message.imageCount) images", systemImage: "photo")
                            .font(.caption)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.2)))
            }
        case .assistant:
            Text(Self.markdown(message.text))
                .frame(maxWidth: .infinity, alignment: .leading)
        case .tool:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "wrench.and.screwdriver").font(.caption)
                Text([message.toolName, message.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption.monospaced())
                    .lineLimit(2)
            }
            .foregroundStyle(.secondary)
        }
    }

    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
