import SwiftUI
import WidgetKit

struct AccountView: View {
    @AppStorage("schoolURL") private var schoolURL = ""
    @AppStorage("username") private var username = ""
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    #if os(iOS)
    @Environment(SyncStore.self) private var store
    #endif
    @State private var password = ""
    @State private var diagnostics = ""
    @State private var showDiagnostics = false
    @State private var isSyncing = false
    @State private var statusMessage = "Connect your SchoolSoft account to sync your schedule."
    @State private var statusType: StatusType = .info

    private enum StatusType {
        case info, success, error
    }

    private let liveService = SchoolSoftClient()
    private let mockService = MockSchoolSoftService()

    var body: some View {
        #if os(macOS)
        form
        #else
        NavigationStack {
            form
                .navigationTitle("SchoolSoft")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            NavigationLink("Settings") { SettingsView() }
                            NavigationLink("Advanced Settings") { AdvancedSettingsView() }
                        } label: {
                            Label("More", systemImage: "gearshape")
                        }
                    }
                }
        }
        #endif
    }

    private var form: some View {
        Form {
            Section("SchoolSoft Account") {
                TextField("School URL", text: $schoolURL, prompt: Text("https://sms13.schoolsoft.se/yourschool"))
                    .textContentType(.URL)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif

                TextField("Username", text: $username)
                    .textContentType(.username)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onChange(of: username) { _, newUsername in
                        loadSavedPassword(for: newUsername)
                    }

                SecureField("Password", text: $password)
                    .textContentType(.password)

                Text("Your password is stored in the system Keychain. Once signed in, the app syncs automatically.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Synchronization") {
                HStack(spacing: 12) {
                    Button(action: syncLiveSchedule) {
                        if isSyncing {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.trailing, 4)
                        }
                        Text("Connect & Sync")
                    }
                    .disabled(isSyncing || schoolURL.isEmpty || username.isEmpty || password.isEmpty)
                    .keyboardShortcut(.defaultAction)

                    #if os(macOS)
                    Button("Settings") {
                        openWindow(id: "settings")
                    }
                    #endif

                    #if os(macOS)
                    Button("Refresh Widget", action: refreshWidget)
                        .disabled(isSyncing)
                    #endif
                }

                Button("Run Diagnostics") { runDiagnostics() }
                    .disabled(isSyncing || schoolURL.isEmpty || username.isEmpty || password.isEmpty)

                Label(statusMessage, systemImage: statusIcon)
                    .font(.footnote)
                    .foregroundStyle(statusColor)
            }
        }
        .formStyle(.grouped)
        #if os(macOS)
        .frame(width: 480)
        .padding()
        #endif
        .onAppear {
            loadSavedPassword(for: username)
        }
        .sheet(isPresented: $showDiagnostics) {
            NavigationStack {
                ScrollView {
                    Text(diagnostics)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle("Diagnostics")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showDiagnostics = false } }
                    ToolbarItem(placement: .cancellationAction) { ShareLink(item: diagnostics) }
                }
            }
        }
    }

    private func runDiagnostics() {
        isSyncing = true
        statusMessage = "Running diagnostics..."
        let creds = SchoolSoftCredentials(schoolURL: schoolURL, username: username, password: password)
        Task { @MainActor in
            diagnostics = await liveService.diagnose(using: creds)
            isSyncing = false
            statusMessage = "Diagnostics finished."
            showDiagnostics = true
        }
    }

    private var statusIcon: String {
        switch statusType {
        case .info: return "info.circle"
        case .success: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        switch statusType {
        case .info: return .secondary
        case .success: return .green
        case .error: return .red
        }
    }

    private func loadSavedPassword(for user: String) {
        guard !user.isEmpty else { return }
        if let saved = KeychainHelper.get(for: user) {
            password = saved
        }
    }

    private func syncLiveSchedule() {
        guard !username.isEmpty, !password.isEmpty, !schoolURL.isEmpty else { return }

        // Save password securely to Keychain
        KeychainHelper.save(password: password, for: username)
        #if os(iOS)
        SharedLogin.save(SchoolSoftCredentials(schoolURL: schoolURL, username: username, password: password))
        #endif

        isSyncing = true
        statusType = .info
        statusMessage = "Connecting to SchoolSoft..."

        let creds = SchoolSoftCredentials(schoolURL: schoolURL, username: username, password: password)

        Task { @MainActor in
            do {
                let snapshot = try await liveService.fetchSnapshot(using: creds)
                ScheduleCache.save(snapshot.schedule)
                if let lunchMenu = snapshot.lunchMenu { ScheduleCache.save(lunchMenu) }
                if let notifications = snapshot.notifications { ScheduleCache.save(notifications) }
                #if os(iOS)
                store.reload()
                #endif
                statusType = .success
                statusMessage = "Successfully synchronized schedule (\(snapshot.schedule.lessons.count) lessons found)."
            } catch {
                ScheduleCache.recordError(error.localizedDescription)
                statusType = .error
                statusMessage = error.localizedDescription
            }
            isSyncing = false
        }
    }

    private func refreshWidget() {
        ScheduleCache.reloadWidgets()
        statusType = .info
        statusMessage = "Widget timeline refresh requested."
    }
}
