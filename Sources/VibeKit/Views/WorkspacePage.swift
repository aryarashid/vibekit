import SwiftUI
import VibeKitCore

extension Server {
    var contextLabel: String {
        [":\(primaryPort)", title, project?.branch, project?.worktreeSlug].compactMap { $0 }.joined(separator: " · ")
    }
}

struct WorkspacePage: View {
    let store: ServerStore
    let back: () -> Void
    let onHeightChange: (CGFloat) -> Void

    @State private var selection: Set<String> = []
    @State private var name = ""
    @State private var workerPaths = ""
    @State private var addingWorker = false
    @State private var confirmation: (Workspace, Workspace.Action?)?
    @State private var error: String?

    private var library: WorkspaceLibrary { store.workspaces }
    private var locked: Bool { library.busy || library.readError || !store.pending.isEmpty || !store.hasScanned }
    private var eligible: [Server] {
        store.servers.filter { server in
            !library.workers.values.contains(where: { $0.pid == server.rootPid }) && Workspace.Member(server) != nil
        }
    }
    private var flagged: [Server] { store.devServers.filter { store.detachedAgents[$0.id] != nil || (!store.isDemo && !$0.directoryExists) } }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Workspaces", subtitle: "Save and run a group of local processes", back: back) { EmptyView() }
            Divider()
            MeasuredScroll(onHeight: { onHeightChange($0 + 47) }) {
                VStack(alignment: .leading, spacing: 12) {
                    if library.readError {
                        Text("Could not read workspace files. Your saved data is unchanged.").foregroundStyle(.red)
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                    if let toast = store.toast { ToastLabel(toast: toast) }
                    if !flagged.isEmpty {
                        Label("Review these servers", systemImage: "exclamationmark.triangle").fontWeight(.semibold)
                        ForEach(flagged) { server in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.contextLabel)
                                Text(store.detachedAgents[server.id].map { "\($0) detached. Check whether you still need this server." }
                                     ?? "Working folder missing. Check before stopping.")
                                    .foregroundStyle(.secondary).font(Theme.metaFont)
                            }
                        }
                    }
                    ForEach(library.saved) { workspace in card(workspace) }
                    if !library.saved.isEmpty { Divider() }
                    Text("New workspace").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                    if eligible.isEmpty {
                        Text("Start a local server in your terminal first. Only processes with a recoverable launch command appear here.")
                            .foregroundStyle(.secondary)
                    } else {
                        builder
                    }
                    Text("Manage containers and system services with their own tools.")
                        .font(Theme.metaFont).foregroundStyle(.secondary)
                }
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
        }
        .onChange(of: eligible.map(\.id)) { _, ids in selection.formIntersection(ids) }
    }

    private func card(_ workspace: Workspace) -> some View {
        let running = workspace.members.filter { member in store.servers.contains(where: member.matches) }.count
            + workspace.workers.filter { library.workers[$0] != nil }.count
        let total = workspace.members.count + workspace.workers.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(workspace.name).fontWeight(.semibold).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("\(running) of \(total) running").font(Theme.metaFont).foregroundStyle(.secondary)
                IconButton(symbol: "trash", help: "Forget \(workspace.name)") { confirmation = (workspace, nil) }
            }
            ForEach(workspace.members) { member in
                let entry = member.entry
                let live = store.servers.contains(where: member.matches)
                HStack {
                    Image(systemName: live ? "circle.fill" : "circle").font(.system(size: 7))
                        .foregroundStyle(live ? Color.green : Color.secondary)
                        .accessibilityLabel(live ? "Running" : "Stopped")
                    Text([entry.title, entry.frameworkName, entry.branch].compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(1).truncationMode(.middle).help(entry.launch.directory)
                    Spacer()
                    Text(verbatim: ":\(entry.port)").monospacedDigit()
                }.font(Theme.metaFont)
            }
            ForEach(workspace.workers, id: \.self) { path in
                Label((path as NSString).lastPathComponent + (library.workers[path] == nil ? " · stopped" : " · running"),
                      systemImage: "gearshape.2").font(Theme.metaFont).help(path)
            }
            if let (selected, action) = confirmation, selected.id == workspace.id {
                HStack {
                    Text(action.map { "\($0.rawValue) this stack?" } ?? "Forget this group?").fontWeight(.medium)
                    Spacer()
                    Button("Cancel") { confirmation = nil }
                    Button(action?.rawValue ?? "Forget", role: .destructive) {
                        confirmation = nil
                        error = nil
                        Task {
                            do {
                                if let action { try await library.perform(action, on: workspace, store: store) }
                                else { try library.forget(workspace) }
                            } catch { self.error = error.localizedDescription }
                        }
                    }.disabled(locked || store.isDemo)
                }
            } else {
                HStack {
                    ForEach(Workspace.Action.allCases, id: \.self) { action in
                        Button(action.rawValue) { confirmation = (workspace, action) }
                            .disabled(locked || (action == .start && running == total) || (action == .stop && running == 0))
                    }
                    if library.busy { ProgressView().controlSize(.small) }
                }
            }
        }
        .controlSize(.small).padding(10)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }

    private var builder: some View {
        let groups = Dictionary(grouping: eligible) { server in
            [server.project?.root ?? server.launch?.directory ?? "", server.project?.branch ?? "",
             server.project?.worktree ?? ""].joined(separator: "\u{0}")
        }
        return VStack(alignment: .leading, spacing: 9) {
            TextField("Workspace name", text: $name).textFieldStyle(.roundedBorder)
            ForEach(groups.keys.sorted(), id: \.self) { root in
                if let items = groups[root], let first = items.first {
                    let project = first.project
                    let folder = project?.root ?? first.launch?.directory ?? ""
                    Text([project?.name ?? (folder as NSString).lastPathComponent, project?.branch, project?.worktree]
                        .compactMap { $0 }.joined(separator: " · "))
                        .fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(folder)
                    ForEach(items) { server in
                        Toggle(isOn: Binding(get: { selection.contains(server.id) }, set: { selected in
                            if selected { selection.insert(server.id) } else { selection.remove(server.id) }
                        })) {
                            HStack {
                                Text([server.framework.name, server.project?.subpath, server.launcher].compactMap { $0 }.joined(separator: " · "))
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(verbatim: ":\(server.primaryPort)").monospacedDigit()
                            }.font(Theme.metaFont)
                        }.toggleStyle(.checkbox).help(server.launch?.directory ?? root)
                    }
                }
            }
            DisclosureGroup("Background workers", isExpanded: $addingWorker) {
                Text("One absolute path per line. Use trusted executable scripts that run in the foreground. Each starts in its own folder.")
                    .font(Theme.metaFont).foregroundStyle(.secondary)
                TextField("/path/to/worker", text: $workerPaths, axis: .vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
            }
            Text("Launch commands and arguments are saved locally. Exclude commands containing secrets.")
                .font(Theme.metaFont).foregroundStyle(.secondary)
            Button("Save workspace") {
                do {
                    let paths = workerPaths.split(whereSeparator: \.isNewline).map(String.init)
                    let workspace = try Workspace(name: name, servers: eligible.filter { selection.contains($0.id) }, workers: paths)
                    try library.save(workspace)
                    error = nil
                    selection = []
                    name = ""
                    workerPaths = ""
                    addingWorker = false
                } catch { self.error = error.localizedDescription }
            }.disabled(locked || store.isDemo || selection.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
