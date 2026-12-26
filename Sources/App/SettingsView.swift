import SwiftUI
import Core

struct SettingsView: View {
    @Bindable var model: AppModel

    @State private var canonicalURLText = ""
    @State private var canonicalToken = ""
    @State private var tokenStatus = ""

    // rsync target, kept as separate fields so the user never has to know
    // rsync's user@host:path syntax.
    @State private var sshUser = ""
    @State private var sshHost = ""
    @State private var sshPath = ""
    @State private var sshIdentity = ""

    var body: some View {
        TabView {
            servers.tabItem { Label("Servers", systemImage: "server.rack") }
            files.tabItem { Label("Files", systemImage: "folder") }
        }
        .frame(width: 500, height: 560)
        .onAppear(perform: loadFields)
    }

    // MARK: - Servers

    private var servers: some View {
        Form {
            Section("Canonical server") {
                TextField("Address", text: $canonicalURLText,
                          prompt: Text("https://example.plex.direct:32400"))
                    .onSubmit(saveCanonicalURL)
                SecureField("Plex token", text: $canonicalToken)
                HStack {
                    Button("Save token") { saveToken() }
                    Text(tokenStatus).font(.caption).foregroundStyle(.secondary)
                }
                Text("Stored in the Keychain, never in plexsat's settings file.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("This machine") {
                LabeledContent("Plex Media Server",
                               value: model.config.localBaseURL.absoluteString)
                Text("plexsat reads watch state from the Plex server running here "
                     + "and mirrors it to the canonical one.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Library") {
                Toggle("Match \"date added\" to the canonical server",
                       isOn: $model.config.matchesLibraryDates)
                Text("Recently Added and date-sorted libraries then read the same "
                     + "here as there. Otherwise each item is dated by when this "
                     + "machine happened to copy it.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Match titles, tags and artwork to the canonical server",
                       isOn: $model.config.syncsMetadata)
                Text("Edits made there are copied here and locked. Nothing is "
                     + "copied the other way, and how tracks are grouped into "
                     + "albums is not changed.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Copy the whole library from the canonical server once a day",
                       isOn: $model.config.mirrorsDatabase)
                Text("Replaces Plex's library here with the canonical one, so albums, playlists and collections are grouped identically. Plex here restarts for a minute or two. Replaces the two matching options above.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.config.mirrorsDatabase {
                    Stepper("Not before \(model.config.databaseMirrorHour):00",
                            value: $model.config.databaseMirrorHour, in: 0...23)
                    Toggle("Bring the artwork too", isOn: $model.config.mirrorsArtwork)
                    Button("Copy the library now") { model.copyLibraryNow() }
                    if let status = model.mirrorStatus {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle("Rescan Plex here after files change",
                       isOn: $model.config.scansAfterChanges)
                Text("Only when plexsat moves the files, and only straight after "
                     + "a pass that found the library drive attached.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Schedule") {
                Stepper("Check every \(model.config.syncIntervalMinutes) min",
                        value: $model.config.syncIntervalMinutes, in: 1...240, step: 5)
            }
        }
        .formStyle(.grouped)
        .onChange(of: canonicalURLText) { _, _ in saveCanonicalURL() }
    }

    // MARK: - Files

    private var files: some View {
        Form {
            Section("Library folders") {
                HStack {
                    TextField("On this machine", text: $model.config.localRoot,
                              prompt: Text("/Volumes/plex"))
                    Button("Choose…") { chooseLocalRoot() }
                }
                TextField("On the canonical server", text: $model.config.canonicalRoot,
                          prompt: Text("/home/you/plex"))
                LabeledContent("Drive") {
                    HStack {
                        Text(model.volume.describing)
                            .foregroundStyle(model.volume.isAttached ? Color.secondary : Color.orange)
                        Button("Pin to current") { model.repinVolume() }
                            .disabled(model.volume.isAttached)
                    }
                }
                Text("plexsat remembers which drive this folder is on and will not "
                     + "transfer or delete anything if a different one, or none, "
                     + "is mounted there.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Both libraries hold the same tree under different roots. "
                     + "plexsat strips these to match items that Plex itself "
                     + "could not identify, such as home videos.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("File transfer") {
                Toggle("Let plexsat move the files", isOn: $model.config.managesFiles)
                Text(model.config.managesFiles
                     ? "plexsat fetches with its own rsync on the same schedule as "
                     + "watch state, and again when the drive is plugged in."
                     : "Something else is moving the files. plexsat only keeps "
                     + "watch state in step, which is the part nothing else does.")
                    .font(.caption).foregroundStyle(.secondary)

                if model.config.managesFiles {
                    Picker("Download order", selection: $model.config.fetchOrder) {
                        ForEach(FetchOrder.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Stepper("Look again after every \(model.config.passBudgetGB) GB",
                            value: $model.config.passBudgetGB, in: 1...500, step: 5)
                    Text("plexsat fetches in batches of this size and re-reads the "
                         + "server between them, so the order is applied to "
                         + "whatever is outstanding at that moment.")
                        .font(.caption).foregroundStyle(.secondary)

                    Picker("When a file is deleted", selection: deletionMode) {
                        ForEach(DeletionMode.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Text(deletionMode.wrappedValue.explanation)
                        .font(.caption).foregroundStyle(.secondary)
                    if model.config.mirrorsDeletions {
                        Stepper("Ask before removing more than \(model.config.deletionTripwire) files",
                                value: $model.config.deletionTripwire, in: 0...500, step: 5)
                    }
                }

                if model.config.managesFiles {
                    TextField("SSH user", text: $sshUser)
                    TextField("Host", text: $sshHost, prompt: Text("euclid.example.com"))
                    TextField("Remote folder", text: $sshPath, prompt: Text("plex"))
                    HStack {
                        TextField("SSH key", text: $sshIdentity,
                                  prompt: Text("~/.ssh/id_example"))
                        Button("Choose…") { chooseIdentity() }
                    }
                    Text("Key authentication only. plexsat never handles an SSH "
                         + "password.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: [sshUser, sshHost, sshPath, sshIdentity]) { _, _ in saveRemote() }
        .onChange(of: model.config.managesFiles) { _, _ in saveRemote() }
    }

    // MARK: - Deletions

    /// The two stored switches, shown as the one choice they amount to.
    enum DeletionMode: CaseIterable {
        case ignore, erase, trash

        var label: String {
            switch self {
            case .ignore: return "Leave the other copy alone"
            case .erase: return "Erase the other copy"
            case .trash: return "Move the other copy to .plexsat-trash"
            }
        }

        var explanation: String {
            switch self {
            case .ignore:
                return "plexsat only adds files here. A file deleted here is not "
                     + "deleted on the canonical server, and is fetched again."
            case .erase:
                return "As when deleting in Plex: space is freed at once and there "
                     + "is no undo. Only files plexsat has seen on both sides "
                     + "count, so an unfinished download is never taken for a "
                     + "deletion."
            case .trash:
                return "The other copy is moved aside and can be put back. It "
                     + "takes up space until you delete that folder yourself."
            }
        }
    }

    private var deletionMode: Binding<DeletionMode> {
        Binding(
            get: {
                guard model.config.mirrorsDeletions else { return .ignore }
                return model.config.keepsTrash ? .trash : .erase
            },
            set: { mode in
                model.config.mirrorsDeletions = mode != .ignore
                model.config.keepsTrash = mode == .trash
            })
    }

    // MARK: - Wiring

    private func loadFields() {
        canonicalURLText = model.config.canonicalBaseURL?.absoluteString ?? ""
        // Read in the background for the same reason the model does: a
        // Keychain prompt must not freeze the window that is being opened.
        Task {
            let stored = await Task.detached { TokenStore.get(.canonical) }.value ?? ""
            if canonicalToken.isEmpty { canonicalToken = stored }
            tokenStatus = canonicalToken.isEmpty ? "" : "saved"
        }
        if let remote = model.config.remote {
            sshUser = remote.user
            sshHost = remote.host
            sshPath = remote.path
            sshIdentity = remote.identityFile ?? ""
        }
    }

    private func saveCanonicalURL() {
        let trimmed = canonicalURLText.trimmingCharacters(in: .whitespaces)
        model.config.canonicalBaseURL = trimmed.isEmpty ? nil : URL(string: trimmed)
    }

    private func saveToken() {
        do {
            try TokenStore.set(canonicalToken.trimmingCharacters(in: .whitespaces),
                               for: .canonical)
            tokenStatus = canonicalToken.isEmpty ? "cleared" : "saved"
        } catch {
            tokenStatus = error.localizedDescription
        }
    }

    private func saveRemote() {
        guard model.config.managesFiles,
              !sshUser.isEmpty, !sshHost.isEmpty, !sshPath.isEmpty else {
            model.config.remote = nil
            return
        }
        model.config.remote = RemoteSpec(
            user: sshUser, host: sshHost, path: sshPath,
            identityFile: sshIdentity.isEmpty ? nil
                : (sshIdentity as NSString).expandingTildeInPath)
    }

    private func chooseLocalRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use as library"
        if panel.runModal() == .OK, let url = panel.url {
            model.config.localRoot = url.path
        }
    }

    private func chooseIdentity() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.prompt = "Use this key"
        if panel.runModal() == .OK, let url = panel.url {
            sshIdentity = url.path
        }
    }
}
