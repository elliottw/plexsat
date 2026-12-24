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
                Text("Both libraries hold the same tree under different roots. "
                     + "plexsat strips these to match items that Plex itself "
                     + "could not identify, such as home videos.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("File transfer") {
                Toggle("Let plexsat move the files", isOn: $model.config.managesFiles)
                Text(model.config.managesFiles
                     ? "plexsat pulls with its own rsync. One-directional: nothing "
                     + "it does can alter the canonical library, and deleting a "
                     + "file here will not delete it there."
                     : "Something else is moving the files. plexsat only keeps "
                     + "watch state in step, which is the part nothing else does.")
                    .font(.caption).foregroundStyle(.secondary)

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
        canonicalToken = TokenStore.get(.canonical) ?? ""
        tokenStatus = canonicalToken.isEmpty ? "" : "saved"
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
