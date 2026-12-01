#if os(iOS)
import SwiftUI

/// Holds the synced data for the iOS app and keeps it fresh automatically.
@MainActor
@Observable
final class SyncStore {
    var schedule: Schedule? = ScheduleCache.load()
    var lunchMenu: LunchMenu? = ScheduleCache.loadLunchMenu()
    var notifications: [SchoolNotification] = ScheduleCache.loadNotifications()
    var isSyncing = false
    var statusMessage = "Connect your SchoolSoft account to sync your schedule."
    var lastError: String?

    private var lastAttempt = Date.distantPast
    private let client = SchoolSoftClient()

    func reload() {
        schedule = ScheduleCache.load()
        lunchMenu = ScheduleCache.loadLunchMenu()
        notifications = ScheduleCache.loadNotifications()
    }

    /// Syncs using the saved login. Does nothing without credentials, and
    /// skips automatic syncs that follow a recent one.
    func sync(force: Bool = false, minimumInterval: TimeInterval = 120) async {
        let defaults = UserDefaults.standard
        let schoolURL = defaults.string(forKey: "schoolURL") ?? ""
        let username = defaults.string(forKey: "username") ?? ""
        guard !schoolURL.isEmpty, !username.isEmpty,
              let password = KeychainHelper.get(for: username), !password.isEmpty,
              !isSyncing else { return }
        guard force || Date().timeIntervalSince(lastAttempt) >= minimumInterval else { return }

        lastAttempt = .now
        isSyncing = true
        defer { isSyncing = false }
        do {
            let snapshot = try await client.fetchSnapshot(
                using: SchoolSoftCredentials(schoolURL: schoolURL, username: username, password: password)
            )
            ScheduleCache.save(snapshot.schedule)
            if let lunch = snapshot.lunchMenu { ScheduleCache.save(lunch) }
            if let notifications = snapshot.notifications { ScheduleCache.save(notifications) }
            lastError = nil
            statusMessage = "Synchronized \(snapshot.schedule.lessons.count) lessons."
            reload()
        } catch {
            lastError = error.localizedDescription
            statusMessage = error.localizedDescription
            ScheduleCache.recordError(error.localizedDescription)
        }
    }
}

/// iOS root: schedule, lunch menu, school notifications and the account/settings screen.
struct RootTabView: View {
    @State private var store = SyncStore()
    @State private var selection = Tab.schedule
    @Environment(\.scenePhase) private var scenePhase

    private enum Tab { case schedule, lunch, notifications, account }

    var body: some View {
        TabView(selection: $selection) {
            ScheduleTabView()
                .tabItem { Label("Schedule", systemImage: "calendar") }
                .tag(Tab.schedule)
            LunchTabView()
                .tabItem { Label("Lunch", systemImage: "fork.knife") }
                .tag(Tab.lunch)
            NotificationsTabView()
                .tabItem { Label("Notifications", systemImage: "bell") }
                .tag(Tab.notifications)
            AccountView()
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
                .tag(Tab.account)
        }
        .environment(store)
        .task {
            if store.schedule == nil && UserDefaults.standard.string(forKey: "username")?.isEmpty ?? true {
                selection = .account
            }
            // Refresh every 10 minutes while the app is open.
            while !Task.isCancelled {
                await store.sync(minimumInterval: 540)
                try? await Task.sleep(for: .seconds(600))
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await store.sync() } }
        }
    }
}

private struct ScheduleTabView: View {
    @Environment(SyncStore.self) private var store
    @State private var selectedDay: Date?
    @Environment(\.scenePhase) private var scenePhase

    private var calendar: Calendar {
        var calendar = Calendar.current
        calendar.firstWeekday = 2
        return calendar
    }

    var body: some View {
        NavigationStack {
            Group {
                if let schedule = store.schedule, !schedule.lessons.isEmpty {
                    TimelineView(.periodic(from: .now, by: 60)) { timeline in
                        let days = schedule.weekdayLessons(for: timeline.date)
                        TabView(selection: dayBinding(days)) {
                            ForEach(days) { day in
                                DayScheduleView(day: day, now: timeline.date)
                                    .tag(day.date)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                        .safeAreaInset(edge: .bottom) {
                            Picker("Day", selection: dayBinding(days)) {
                                ForEach(days) { day in
                                    Text(calendar.isDateInToday(day.date)
                                         ? "● " + day.date.formatted(.dateTime.weekday(.abbreviated))
                                         : day.date.formatted(.dateTime.weekday(.abbreviated)))
                                        .tag(day.date)
                                }
                            }
                            .pickerStyle(.segmented)
                            .padding(.horizontal)
                            .padding(.vertical, 8)
                            .background(.bar)
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No Schedule",
                        systemImage: "calendar",
                        description: Text("Sign in on the Account tab and your schedule will sync automatically.")
                    )
                }
            }
            .navigationTitle("Schedule")
            // Jump back to today whenever the tab or app comes back into view.
            .onAppear { selectedDay = nil }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { selectedDay = nil }
            }
            .refreshable { await store.sync(force: true) }
        }
    }

    /// Defaults to today, or the next school day on weekends.
    private func dayBinding(_ days: [WeekdaySchedule]) -> Binding<Date> {
        Binding(
            get: {
                if let selectedDay, days.contains(where: { $0.date == selectedDay }) { return selectedDay }
                let today = days.first { calendar.isDateInToday($0.date) }
                return (today ?? days.first { $0.date > .now } ?? days.last)?.date ?? .now
            },
            set: { selectedDay = $0 }
        )
    }
}

private struct DayScheduleView: View {
    let day: WeekdaySchedule
    let now: Date
    @State private var didScroll = false

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if day.lessons.isEmpty {
                    Text("No lessons").foregroundStyle(.secondary)
                }
                ForEach(Array(day.lessons.enumerated()), id: \.element.id) { index, lesson in
                    VStack(alignment: .leading, spacing: 0) {
                        LessonRow(lesson: lesson, isCurrent: lesson.isActive(at: now), now: now)
                            .id(lesson.id)

                        if index + 1 < day.lessons.count {
                            let minutes = Int(day.lessons[index + 1].start.timeIntervalSince(lesson.end) / 60)
                            if minutes > 0 {
                                Label("\(breakDurationText(minutes)) break", systemImage: "cup.and.saucer")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 5)
                                    .padding(.leading, 4)
                            }
                        }
                    }
                }
            }
            .onAppear {
                guard !didScroll,
                      let target = day.lessons.first(where: { $0.isActive(at: now) })
                        ?? day.lessons.first(where: { $0.start > now }) else { return }
                didScroll = true
                Task { @MainActor in
                    await Task.yield()
                    withAnimation { proxy.scrollTo(target.id, anchor: .center) }
                }
            }
        }
    }

    private func breakDurationText(_ minutes: Int) -> String {
        let hours = minutes / 60
        let remaining = minutes % 60
        switch (hours, remaining) {
        case (0, _): return "\(minutes) min"
        case (_, 0): return "\(hours) hr"
        default: return "\(hours) hr \(remaining) min"
        }
    }
}

private struct LessonRow: View {
    let lesson: Lesson
    let isCurrent: Bool
    let now: Date

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if lesson.isPast(at: now) && !lesson.isCancelled {
                Image(systemName: attendanceSymbol)
                    .foregroundStyle(attendanceColor)
                    .font(.title3)
                    .accessibilityLabel(attendanceLabel)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(lesson.subject)
                        .font(.headline)
                        .strikethrough(lesson.isCancelled)
                    Spacer()
                    if isCurrent && !lesson.isCancelled {
                        Label("Now", systemImage: "circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                    }
                    Text(lesson.formattedTimeRange)
                        .font(.subheadline)
                        .strikethrough(lesson.isCancelled)
                        .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                }
                let details = [lesson.isCancelled ? "Cancelled" : nil, lesson.room, lesson.teacher]
                    .compactMap { $0 }.filter { !$0.isEmpty }
                if !details.isEmpty {
                    Text(details.joined(separator: " · "))
                        .font(.footnote)
                        .strikethrough(lesson.isCancelled)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .foregroundStyle(lesson.isCancelled ? Color.secondary : Color.primary)
        .opacity(lesson.isCancelled ? 0.5 : 1)
        .padding(.vertical, isCurrent ? 4 : 0)
        .listRowBackground(isCurrent && !lesson.isCancelled ? Color.accentColor.opacity(0.14) : Color.clear)
    }

    private var attendanceSymbol: String {
        lesson.attendance == .unknown ? "circle.fill" : "checkmark.circle.fill"
    }

    private var attendanceColor: Color {
        switch lesson.attendance {
        case .unknown: .gray
        case .present: .green
        case .late: .yellow
        case .absent: .red
        }
    }

    private var attendanceLabel: String {
        switch lesson.attendance {
        case .unknown: "Attendance not available"
        case .present: "Present"
        case .late: "Late"
        case .absent: "Absent"
        }
    }
}

private struct NotificationDetailView: View {
    let item: SchoolNotification

    private var rendered: AttributedString {
        let source = item.fullText ?? item.body ?? ""
        return (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(source)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(item.title).font(.title2.bold())
                if let date = item.date {
                    Label("Sent \(date.formatted(date: .long, time: .shortened))", systemImage: "clock")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if let sender = item.sender {
                    Label(sender, systemImage: "person").font(.subheadline).foregroundStyle(.secondary)
                }
                Text(rendered).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NotificationsTabView: View {
    @Environment(SyncStore.self) private var store

    var body: some View {
        NavigationStack {
            Group {
                if store.notifications.isEmpty {
                    ContentUnavailableView(
                        "No Notifications",
                        systemImage: "bell",
                        description: Text("SchoolSoft notifications appear here after your account syncs.")
                    )
                } else {
                    List(store.notifications) { item in
                        NavigationLink {
                            NotificationDetailView(item: item)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title).font(.headline)
                                if let body = item.body {
                                    Text(body).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                }
                                if let date = item.date {
                                    Text(date.formatted(.dateTime.day().month().year().hour().minute()))
                                        .font(.caption).foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Notifications")
            .refreshable { await store.sync(force: true) }
        }
    }
}

private struct LunchTabView: View {
    @Environment(SyncStore.self) private var store
    @State private var mode: LunchMenuMode = ScheduleCache.lunchMenuMode

    var body: some View {
        NavigationStack {
            Group {
                if let menu = store.lunchMenu, !menu.days.isEmpty {
                    List {
                        Picker("Show", selection: $mode) {
                            ForEach(LunchMenuMode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: mode) { _, newValue in ScheduleCache.lunchMenuMode = newValue }

                        ForEach(menu.days) { day in
                            Section(day.date.formatted(.dateTime.weekday(.wide).day().month())) {
                                let dishes = day.dishes(for: mode)
                                if dishes.isEmpty {
                                    Text("No lunch listed").foregroundStyle(.secondary)
                                }
                                ForEach(dishes, id: \.self) { Text($0) }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No Lunch Menu",
                        systemImage: "fork.knife",
                        description: Text("Sign in on the Account tab and the menu will sync automatically.")
                    )
                }
            }
            .navigationTitle("Lunch")
            .refreshable { await store.sync(force: true) }
        }
    }
}
#endif
