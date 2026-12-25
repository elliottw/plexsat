import SwiftUI
import Core

@main
struct PlexsatApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            // Filled while there is something queued, so a glance at the menu
            // bar tells you whether the canonical server is up to date.
            Image(systemName: model.pendingCount > 0
                  ? "antenna.radiowaves.left.and.right.circle.fill"
                  : "antenna.radiowaves.left.and.right.circle")
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
        }
    }
}

struct MenuView: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if case let .needsSetup(missing) = model.status {
                setupPrompt(missing)
            } else {
                if case let .pullingFiles(progress) = model.status {
                    transfer(progress)
                }
                if model.config.managesFiles {
                    drive
                    held
                }
                queue
                Divider()
                actions
            }

            Divider()
            footer
        }
        .padding(12)
        .frame(width: 300)
    }

    private var header: some View {
        HStack {
            Text("plexsat").font(.headline)
            Spacer()
            Text(model.status.summary)
                .font(.caption)
                .foregroundStyle(isFailed ? .red : .secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private var isFailed: Bool {
        if case .failed = model.status { return true }
        return false
    }

    private func setupPrompt(_ missing: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Before plexsat can run it needs:")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(missing, id: \.self) { item in
                Text("• \(item)").font(.caption)
            }
            Button("Open Settings…") { openSettings() }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
        }
    }

    private func transfer(_ progress: RsyncProgress) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: Double(progress.percent), total: 100)
            HStack {
                Text(progress.formattedBytes)
                Spacer()
                Text(progress.rate)
                if let remaining = progress.filesRemaining, let total = progress.filesTotal {
                    Text("· \(total - remaining)/\(total)")
                }
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// Says so when the library drive is not the one plexsat expects, since
    /// that is the reason nothing is being fetched.
    @ViewBuilder
    private var drive: some View {
        if !model.volume.isAttached {
            Label(model.volume.describing, systemImage: "externaldrive.badge.exclamationmark")
                .font(.caption).foregroundStyle(.orange)
            Text("File sync is paused. Watch state still syncs.")
                .font(.caption2).foregroundStyle(.secondary)
        } else if let files = model.lastFiles {
            Text(files.describing).font(.caption2).foregroundStyle(.tertiary)
        }
    }

    /// Deletions over the tripwire. Nothing happens to these until a person
    /// says which way they go.
    @ViewBuilder
    private var held: some View {
        if !model.heldUp.isEmpty {
            heldBlock(title: "\(model.heldUp.count) files deleted here are still on the canonical server",
                      paths: model.heldUp,
                      confirm: ("Delete there too", { model.applyHeldUp() }),
                      undo: ("Bring them back", { model.restoreHeldUp() }))
        }
        if !model.heldDown.isEmpty {
            heldBlock(title: "\(model.heldDown.count) files were removed from the canonical server",
                      paths: model.heldDown,
                      confirm: ("Remove here too", { model.applyHeldDown() }),
                      undo: ("Keep them here", { model.keepHeldDown() }))
        }
    }

    private func heldBlock(title: String, paths: [String],
                           confirm: (String, () -> Void),
                           undo: (String, () -> Void)) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).fixedSize(horizontal: false, vertical: true)
            ForEach(paths.prefix(3), id: \.self) { path in
                Text((path as NSString).lastPathComponent)
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if paths.count > 3 {
                Text("and \(paths.count - 3) more").font(.caption2).foregroundStyle(.tertiary)
            }
            HStack {
                Button(confirm.0, action: confirm.1)
                Button(undo.0, action: undo.1)
            }
            .font(.caption)
            Text(model.config.keepsTrash
                 ? "Removed files go to .plexsat-trash and can be put back."
                 : "Removed files are erased. There is no undo.")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.pendingCount == 0
                     ? "Canonical server is up to date"
                     : "\(model.pendingCount) waiting to go up")
                    .font(.caption)
                Spacer()
                if model.pendingCount > 0 {
                    Button("Send now") { model.flushNow() }
                        .buttonStyle(.link).font(.caption)
                }
            }
            if !model.recent.isEmpty {
                ForEach(model.recent) { entry in
                    HStack(spacing: 6) {
                        Image(systemName: entry.isPending ? "clock" : "checkmark.circle")
                            .foregroundStyle(entry.isPending ? .orange : .green)
                            .font(.caption2)
                        Text(entry.title).font(.caption2).lineLimit(1)
                        Spacer()
                        Text(entry.change.describing)
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if let report = model.lastReport {
                Text(report.describing)
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button("Sync watch state now") { model.reconcileNow() }
            if model.config.managesFiles {
                if model.fileStatus == .idle || model.isFileFailure {
                    Button("Sync files now") { model.syncFilesNow() }
                } else {
                    Button("Stop file sync") { model.stopFiles() }
                }
            }
            Button("Open Plex") {
                if let url = URL(string: "\(model.config.localBaseURL.absoluteString)/web") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        .buttonStyle(.link)
        .font(.caption)
    }

    private var footer: some View {
        HStack {
            if let last = model.lastReconcile {
                Text("Checked \(last.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Settings…") { openSettings() }.buttonStyle(.link).font(.caption2)
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.link).font(.caption2)
        }
    }
}
