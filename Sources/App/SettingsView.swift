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
        .frame(width: 480, height: 400)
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
                    Toggle("Mirror deletions", isOn: $model.config.mirrorsDeletions)
                    Text(model.config.mirrorsDeletions
                         ? "A file deleted on either side is removed from the other. "
                         + "Only files plexsat has seen on both sides count, so a "
                         + "half-finished download is never mistaken for a deletion."
                         : "plexsat only adds files here. Deleting a file here does "
                         + "not delete it on the canonical server, and it will be "
                         + "fetched again.")
                        .font(.caption).foregroundStyle(.secondary)
                    if model.config.mirrorsDeletions {
                        Toggle("Keep removed files in .plexsat-trash",
                               isOn: $model.config.keepsTrash)
                        Text(model.config.keepsTrash
                             ? "Removed files are moved aside and can be put back. "
                             + "They take up space until you delete that folder."
                             : "Removed files are erased, as when deleting in Plex. "
                             + "Space is freed at once and there is no undo.")
                            .font(.caption).foregroundStyle(.secondary)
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
