import ClaudemanKit
import SwiftUI

/// Pairs this Mac with another computer running Claudeman, the same way the iPhone app does:
/// pick it (or type its address), then type the code it shows under Settings › Remote › Pair Device.
struct LinkComputerView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var discovery = Discovery()
    @ObservedObject private var linked = LinkedComputers.shared

    @State private var host = ""
    @State private var port = Int(RemoteAPI.defaultPort)
    @State private var code = ""
    @State private var selectedName: String?
    @State private var isResolving = false
    @State private var isLinking = false
    @State private var error: String?

    private var ownName: String { RemoteAccess.shared.serviceName }

    private var candidates: [DiscoveredComputer] {
        let linkedNames = Set(linked.computers.map(\.name))
        return discovery.computers.filter { $0.name != ownName && !linkedNames.contains($0.name) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    if candidates.isEmpty {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Looking for computers…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(candidates) { computer in
                        Button {
                            Task { await choose(computer) }
                        } label: {
                            HStack {
                                Image(systemName: "desktopcomputer")
                                Text(computer.name)
                                Spacer()
                                if selectedName == computer.name {
                                    if isResolving {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    }
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if let problem = discovery.problem {
                        Text(problem).font(.caption).foregroundStyle(.orange)
                    }
                } header: {
                    Text("On This Network")
                } footer: {
                    Text("A computer appears here when Claudeman is open on it and remote control is turned on in its Settings › Remote.")
                }

                Section("Address") {
                    TextField("Host or IP address", text: $host)
                    TextField("Port", value: $port, format: .number.grouping(.never))
                    Text("Away from home? Use the computer's Tailscale address (100.x.x.x) or MagicDNS name.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section {
                    TextField("6-digit code", text: $code)
                        .font(.title3.monospacedDigit())
                } header: {
                    Text("Pairing Code")
                } footer: {
                    Text("On the other computer, open Claudeman › Settings › Remote and click “Pair Device…”, then type the code it shows.")
                }

                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    Task { await link() }
                } label: {
                    if isLinking { ProgressView().controlSize(.small) } else { Text("Link") }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isLinking || host.trimmingCharacters(in: .whitespaces).isEmpty || code.filter(\.isNumber).count != 6)
            }
            .padding()
        }
        .frame(width: 460, height: 560)
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop() }
    }

    private func choose(_ computer: DiscoveredComputer) async {
        selectedName = computer.name
        isResolving = true
        defer { isResolving = false }
        guard let resolved = await Discovery.resolve(computer) else {
            error = "Couldn't reach \(computer.name). Try its address instead."
            return
        }
        error = nil
        host = resolved.host
        port = Int(resolved.port)
    }

    private func link() async {
        guard let port = UInt16(exactly: port) else {
            error = "That port isn't valid."
            return
        }
        isLinking = true
        defer { isLinking = false }
        do {
            try await linked.link(host: host, port: port, code: code.filter(\.isNumber))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
