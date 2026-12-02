#if os(macOS)
import AppKit
#endif
import SwiftUI
import WidgetKit

/// Diagnostic and developer-facing settings that a normal user shouldn't
/// need to find day to day -- kept separate from the regular Settings
/// window so that one stays focused on the handful of options someone
/// actually wants to change. Reached via the app menu's "Advanced
/// Settings…" item (Cmd+,), which used to open this content's regular
/// counterpart before the two were split apart.
struct AdvancedSettingsView: View {
    @AppStorage("username") private var username = ""
    #if os(iOS)
    @AppStorage("schoolURL") private var schoolURL = ""
    @State private var diagnostics = ""
    @State private var showDiagnostics = false
    @State private var isRunningDiagnostics = false
    #endif
    @State private var cachedSchedule: Schedule? = ScheduleCache.load()
    @State private var statusMessage: String?

    var body: some View {
        Form {
            if let schedule = cachedSchedule {
                Section("Cached Schedule Status") {
                    LabeledContent("Lessons today", value: "\(schedule.lessons(for: .now).count) lessons")

                    if let active = schedule.activeLesson() {
                        LabeledContent("Now in progress", value: "\(active.subject) (\(active.room ?? "No room"))")
                    } else if let next = schedule.nextLesson() {
                        LabeledContent("Next up", value: "\(next.subject) at \(next.start.formatted(date: .omitted, time: .shortened))")
                    } else {
                        LabeledContent("Status", value: "No active or upcoming lessons today")
                    }

                    if let lastSync = ScheduleCache.lastSyncDate {
                        LabeledContent("Last synced", value: lastSync.formatted(date: .abbreviated, time: .shortened))
                    }

                    LabeledContent("Lunch menu", value: ScheduleCache.loadLunchMenu() != nil ? "Synced" : "Not synced")

                    Button("Clear Cached Schedule & Credentials", role: .destructive, action: clearAllData)
                        .font(.footnote)
                }
            }

            Section("Shared Cache") {
                LabeledContent("Cache File Location", value: ScheduleCache.sharedCacheDirectoryPath)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)

                LabeledContent("Schedule Cached", value: ScheduleCache.load() != nil ? "Yes" : "No")
                LabeledContent("Lunch Menu Cached", value: ScheduleCache.loadLunchMenu() != nil ? "Yes" : "No")

                if let date = ScheduleCache.lastSyncDate {
                    LabeledContent("Last Synced", value: date.formatted(date: .abbreviated, time: .shortened))
                }

                if let error = ScheduleCache.lastError {
                    LabeledContent("Last Sync Error", value: error)
                        .foregroundStyle(.red)
                }

                #if os(macOS)
                Button("Reveal Cache Folder in Finder") {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: ScheduleCache.sharedCacheDirectoryPath)
                }
                .font(.footnote)
                #endif
            }

            Section("Widget") {
                Text("WidgetKit updates are scheduled based on lesson transition times and system budget policies, so a manual refresh is rarely needed.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button("Force Reload Widget Timelines") {
                    ScheduleCache.reloadWidgets()
                    statusMessage = "Requested a widget timeline reload."
                }
                .font(.footnote)
            }

            #if os(iOS)
            Section("Diagnostics") {
                Text("Tests each SchoolSoft connection with your saved login and shows the raw results, which you can share when something isn't syncing.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button(isRunningDiagnostics ? "Running…" : "Run Diagnostics", action: runDiagnostics)
                    .font(.footnote)
                    .disabled(isRunningDiagnostics)
            }
            #endif

            Section("Developer / Testing") {
                Text("Loads placeholder data so you can preview the widgets without a real SchoolSoft account.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button("Load Sample Schedule") {
                    loadSampleSchedule()
                }
                .font(.footnote)
            }

            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            }
        }
        .formStyle(.grouped)
        #if os(macOS)
        .frame(width: 480)
        .padding()
        #else
        .navigationTitle("Advanced Settings")
        #endif
        .onAppear {
            cachedSchedule = ScheduleCache.load()
        }
        #if os(iOS)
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
        #endif
    }

    #if os(iOS)
    private func runDiagnostics() {
        guard let password = KeychainHelper.get(for: username), !schoolURL.isEmpty, !username.isEmpty else {
            diagnostics = "Sign in on the Account screen first."
            showDiagnostics = true
            return
        }
        isRunningDiagnostics = true
        let creds = SchoolSoftCredentials(schoolURL: schoolURL, username: username, password: password)
        Task { @MainActor in
            diagnostics = await SchoolSoftClient().diagnose(using: creds)
            isRunningDiagnostics = false
            showDiagnostics = true
        }
    }
    #endif

    private func loadSampleSchedule() {
        let sample = Schedule.sample
        ScheduleCache.save(sample)
        ScheduleCache.save(LunchMenu.sample)
        cachedSchedule = sample
        statusMessage = "Loaded sample schedule with \(sample.lessons.count) lessons for testing."
    }

    private func clearAllData() {
        KeychainHelper.delete(for: username)
        ScheduleCache.clear()
        cachedSchedule = nil
        statusMessage = "All cached data and credentials have been cleared."
    }
}
