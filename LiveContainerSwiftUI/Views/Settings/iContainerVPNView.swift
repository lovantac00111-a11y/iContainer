import BackgroundTasks
import Foundation
import ObjectiveC
import SwiftUI
import UIKit
import UserNotifications

enum LCAutoRefreshInterval: Int, CaseIterable, Identifiable {
    case off = 0
    case hours6 = 6
    case hours12 = 12
    case daily = 24
    case every3Days = 72
    case every5Days = 120

    var id: Int { rawValue }

    var seconds: TimeInterval {
        TimeInterval(rawValue) * 3600
    }

    var displayName: String {
        switch self {
        case .off: return "Tắt"
        case .hours6: return "Mỗi 6 giờ"
        case .hours12: return "Mỗi 12 giờ"
        case .daily: return "Mỗi ngày (24 giờ)"
        case .every3Days: return "Mỗi 3 ngày"
        case .every5Days: return "Mỗi 5 ngày"
        }
    }
}

private final class LCBackgroundTaskBox: @unchecked Sendable {
    let task: BGAppRefreshTask
    private let lock = NSLock()
    private var completed = false

    init(_ task: BGAppRefreshTask) {
        self.task = task
    }

    func complete(success: Bool) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        task.setTaskCompleted(success: success)
    }
}

private final class LCBackgroundTaskRegistration: @unchecked Sendable {
    private let lock = NSLock()
    private var registered = false

    func claimOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !registered else { return false }
        registered = true
        return true
    }
}

private let lcAutoRefreshBGTaskRegistration = LCBackgroundTaskRegistration()

private typealias LCSideStoreProgressBlock = @convention(block) (Double) -> Void
private typealias LCSideStoreCompletionBlock = @convention(block) (NSError?) -> Void
private typealias LCSideStoreRefreshAllIMP = @convention(c) (
    AnyClass,
    Selector,
    LCSideStoreProgressBlock,
    LCSideStoreCompletionBlock
) -> Void

@MainActor
final class LCAutoRefreshManager: ObservableObject {
    static let shared = LCAutoRefreshManager()
    nonisolated static let bgTaskIdentifier = "com.kdt.livecontainer.autorefresh"
    private static let reminderIdentifier = "com.livecontainer.autorefresh.reminder"

    private enum Keys {
        static let intervalHours = "LCAutoRefreshIntervalHours"
        static let refreshOnLaunch = "LCAutoRefreshOnLaunch"
        static let reminderEnabled = "LCAutoRefreshReminderEnabled"
        static let lastSuccess = "LCAutoRefreshLastSuccessDate"
        static let lastAttempt = "LCAutoRefreshLastAttemptDate"
        static let lastError = "LCAutoRefreshLastError"
    }

    @Published var interval: LCAutoRefreshInterval {
        didSet {
            guard interval != oldValue else { return }
            UserDefaults.standard.set(interval.rawValue, forKey: Keys.intervalHours)
            reschedule()
        }
    }

    @Published var refreshOnLaunch: Bool {
        didSet {
            guard refreshOnLaunch != oldValue else { return }
            UserDefaults.standard.set(refreshOnLaunch, forKey: Keys.refreshOnLaunch)
        }
    }

    @Published var reminderEnabled: Bool {
        didSet {
            guard reminderEnabled != oldValue else { return }
            UserDefaults.standard.set(reminderEnabled, forKey: Keys.reminderEnabled)
            if reminderEnabled {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] _, _ in
                    Task { @MainActor in
                        self?.scheduleExpiryReminder()
                    }
                }
            } else {
                scheduleExpiryReminder()
            }
        }
    }

    @Published private(set) var isRefreshing = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var lastSuccessDate: Date?
    @Published private(set) var lastAttemptDate: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var nextScheduledDate: Date?
    @Published private(set) var backgroundScheduleError: String?

    private let automaticRetryCooldown: TimeInterval = 15 * 60

    private init() {
        let defaults = UserDefaults.standard
        self.interval = LCAutoRefreshInterval(rawValue: defaults.integer(forKey: Keys.intervalHours)) ?? .off
        if defaults.object(forKey: Keys.refreshOnLaunch) == nil {
            self.refreshOnLaunch = true
        } else {
            self.refreshOnLaunch = defaults.bool(forKey: Keys.refreshOnLaunch)
        }
        if defaults.object(forKey: Keys.reminderEnabled) == nil {
            self.reminderEnabled = false
        } else {
            self.reminderEnabled = defaults.bool(forKey: Keys.reminderEnabled)
        }
        let successTs = defaults.double(forKey: Keys.lastSuccess)
        self.lastSuccessDate = successTs > 0 ? Date(timeIntervalSince1970: successTs) : nil
        let attemptTs = defaults.double(forKey: Keys.lastAttempt)
        self.lastAttemptDate = attemptTs > 0 ? Date(timeIntervalSince1970: attemptTs) : nil
        self.lastError = defaults.string(forKey: Keys.lastError)
        self.nextScheduledDate = computeNextDueDate()
    }

    nonisolated static func registerBackgroundTask() {
        guard lcAutoRefreshBGTaskRegistration.claimOnce() else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: bgTaskIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let box = LCBackgroundTaskBox(refreshTask)
            let work = Task { @MainActor in
                let succeeded = await LCAutoRefreshManager.shared.handleBackgroundRefresh()
                box.complete(success: succeeded)
            }
            refreshTask.expirationHandler = {
                work.cancel()
                box.complete(success: false)
            }
        }
    }

    func reschedule() {
        scheduleBackgroundTask()
        scheduleExpiryReminder()
    }

    private func computeNextDueDate() -> Date? {
        guard interval != .off else { return nil }
        let base = lastSuccessDate ?? Date()
        return max(Date().addingTimeInterval(60), base.addingTimeInterval(interval.seconds))
    }

    func scheduleBackgroundTask() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.bgTaskIdentifier)
        backgroundScheduleError = nil
        guard interval != .off else {
            nextScheduledDate = nil
            return
        }
        let earliest = computeNextDueDate() ?? Date().addingTimeInterval(interval.seconds)
        nextScheduledDate = earliest
        let request = BGAppRefreshTaskRequest(identifier: Self.bgTaskIdentifier)
        request.earliestBeginDate = earliest
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            backgroundScheduleError = error.localizedDescription
        }
    }

    func scheduleExpiryReminder() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.reminderIdentifier])
        guard reminderEnabled else { return }

        let base = lastSuccessDate ?? Date()
        let leadSeconds: TimeInterval = interval != .off ? interval.seconds : (5 * 24 * 3600)
        let fireDate = base.addingTimeInterval(leadSeconds)
        let fireInterval = fireDate.timeIntervalSinceNow
        guard fireInterval >= 60 else { return }

        let content = UNMutableNotificationContent()
        content.title = "Đến lịch làm mới iContainer"
        content.body = "Bật LocalDevVPN trên Wi-Fi rồi bấm Làm mới ngay để gia hạn chứng chỉ 7 ngày."
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: fireInterval, repeats: false)
        let request = UNNotificationRequest(identifier: Self.reminderIdentifier, content: content, trigger: trigger)
        center.add(request)
    }

    func handleForegroundActive() {
        guard interval != .off, refreshOnLaunch, !isRefreshing, UserDefaults.sideStoreExist() else { return }
        if let lastAttemptDate, Date().timeIntervalSince(lastAttemptDate) < automaticRetryCooldown {
            return
        }
        let isDue: Bool
        if let lastSuccessDate {
            isDue = Date().timeIntervalSince(lastSuccessDate) >= interval.seconds
        } else {
            isDue = true
        }
        guard isDue else {
            scheduleBackgroundTask()
            return
        }
        Task {
            _ = await self.refreshNow(automatic: true)
        }
    }

    private func handleBackgroundRefresh() async -> Bool {
        scheduleBackgroundTask()
        guard interval != .off, UserDefaults.sideStoreExist() else { return true }
        return await refreshNow(automatic: true)
    }

    @discardableResult
    func refreshNow(automatic: Bool = false) async -> Bool {
        guard !isRefreshing else { return false }
        guard UserDefaults.sideStoreExist() else {
            recordFailure("Bản cài đặt này không có SideStore tích hợp.")
            return false
        }
        guard #available(iOS 17.0, *) else {
            recordFailure("Làm mới tự động trực tiếp yêu cầu iOS 17 trở lên.")
            return false
        }
        guard let bridgeClass = NSClassFromString("LCSideStoreRefreshBridge"),
              let method = class_getClassMethod(bridgeClass, NSSelectorFromString("refreshAllAppsWithProgress:completion:")) else {
            recordFailure("Không tìm thấy SideStoreSupport.framework để gọi làm mới.")
            return false
        }

        isRefreshing = true
        progress = 0
        lastError = nil
        let attemptDate = Date()
        lastAttemptDate = attemptDate
        UserDefaults.standard.set(attemptDate.timeIntervalSince1970, forKey: Keys.lastAttempt)

        let imp = unsafeBitCast(method_getImplementation(method), to: LCSideStoreRefreshAllIMP.self)
        let selector = NSSelectorFromString("refreshAllAppsWithProgress:completion:")

        let error: NSError? = await withCheckedContinuation { continuation in
            let progressBlock: LCSideStoreProgressBlock = { [weak self] fraction in
                Task { @MainActor in
                    self?.progress = min(max(fraction, 0), 1)
                }
            }
            let completionBlock: LCSideStoreCompletionBlock = { err in
                continuation.resume(returning: err)
            }
            imp(bridgeClass, selector, progressBlock, completionBlock)
        }

        isRefreshing = false
        if let error {
            let prefix = automatic ? "[Tự động] " : ""
            recordFailure(prefix + error.localizedDescription)
            scheduleBackgroundTask()
            return false
        }

        let now = Date()
        lastSuccessDate = now
        lastError = nil
        progress = 1.0
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Keys.lastSuccess)
        UserDefaults.standard.removeObject(forKey: Keys.lastError)
        reschedule()
        return true
    }

    private func recordFailure(_ message: String) {
        lastError = message
        UserDefaults.standard.set(message, forKey: Keys.lastError)
    }
}

/// Màn hình cấu hình và lập lịch Tự động làm mới (Auto-Refresh) cho LiveContainer + SideStore.
struct LCAutoRefreshView: View {
    @StateObject private var manager = LCAutoRefreshManager.shared
    @State private var showingCopiedAlert = false
    @State private var copiedText = ""

    private let appStoreLocalDevVPNURL = URL(string: "https://apps.apple.com/app/localdevvpn/id6755608044")!
    private let shortcutsSchemeURL = URL(string: "shortcuts://")!
    private let sideStoreSchemeURL = URL(string: "sidestore://")!
    private let sideStoreBackupSchemeURL = URL(string: "sidestore-com.kdt.livecontainer://")!
    private let defaultAnisetteURL = "https://mac-ani.jkcoxson.com"

    var body: some View {
        Form {
            // MARK: - Lập lịch & Chạy trực tiếp trong app
            Section {
                Picker("Chu kỳ làm mới", selection: $manager.interval) {
                    ForEach(LCAutoRefreshInterval.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }

                if manager.interval != .off {
                    Toggle("Tự làm mới khi mở app nếu quá hạn", isOn: $manager.refreshOnLaunch)
                }

                Toggle("Thông báo nhắc khi đến lịch", isOn: $manager.reminderEnabled)

                Button {
                    Task {
                        _ = await manager.refreshNow(automatic: false)
                    }
                } label: {
                    HStack {
                        if manager.isRefreshing {
                            ProgressView()
                                .padding(.trailing, 4)
                            Text("Đang làm mới… \(Int(manager.progress * 100))%")
                        } else {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .foregroundColor(.blue)
                            Text("Làm mới ngay (Refresh All)")
                        }
                    }
                }
                .disabled(manager.isRefreshing || !UserDefaults.sideStoreExist())

                if manager.isRefreshing {
                    ProgressView(value: manager.progress, total: 1.0)
                }

                HStack {
                    Text("Lần thành công gần nhất")
                    Spacer()
                    Text(formatDate(manager.lastSuccessDate))
                        .foregroundColor(.secondary)
                }

                if let nextDate = manager.nextScheduledDate, manager.interval != .off {
                    HStack {
                        Text("Lịch chạy dự kiến")
                        Spacer()
                        Text(formatDate(nextDate))
                            .foregroundColor(.secondary)
                    }
                }

                if let error = manager.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(.red)
                }

                if let bgError = manager.backgroundScheduleError {
                    Text("BGTask: \(bgError)")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            } header: {
                Text("Lập lịch trong iContainer")
            } footer: {
                Text("Lịch chạy nền dùng BGAppRefreshTask và kiểm tra khi mở app. Yêu cầu LocalDevVPN đang bật trên Wi-Fi. Để tự động bật/tắt LocalDevVPN đúng giờ, hãy tạo Tự động hóa trong ứng dụng Phím tắt (Shortcuts) bên dưới.")
            }

            // MARK: - Thao tác nhanh
            Section {
                Button {
                    openSideStore()
                } label: {
                    HStack {
                        Image(systemName: "arrow.up.forward.app.fill")
                            .foregroundColor(.purple)
                        Text("Mở SideStore tích hợp")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Button {
                    UIApplication.shared.open(shortcutsSchemeURL)
                } label: {
                    HStack {
                        Image(systemName: "sparkles.rectangle.stack.fill")
                            .foregroundColor(.indigo)
                        Text("Mở Phím tắt (Shortcuts) để hẹn giờ tự bật VPN")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Link(destination: appStoreLocalDevVPNURL) {
                    HStack {
                        Image(systemName: "arrow.down.app.fill")
                            .foregroundColor(.blue)
                        Text("Tải LocalDevVPN trên App Store")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    HStack {
                        Image(systemName: "gearshape.fill")
                            .foregroundColor(.gray)
                        Text("Mở Cài đặt hệ thống (Wi-Fi / Thông báo)")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("Thao tác nhanh")
            }

            // MARK: - Hướng dẫn 3 bước (SideStore 0.7.0 + Shortcuts)
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    StepRow(
                        number: "1",
                        title: "Cài đặt và cấu hình LocalDevVPN",
                        details: """
                        • Tải LocalDevVPN từ App Store (miễn phí).
                        • Kết nối Wi-Fi (Cài đặt > Wi-Fi > ⓘ để xem dải IP, vd: 192.168.1.x).
                        • Mở LocalDevVPN > Settings > Network Configuration:
                          - Tunnel IP & Device IP cùng dải Wi-Fi (hoặc giữ mặc định nếu hoạt động).
                          - Bật VPN và cấp quyền cấu hình VPN trên iPhone.
                        """
                    )

                    Divider()

                    StepRow(
                        number: "2",
                        title: "Đăng nhập SideStore tích hợp và chạy thử",
                        details: """
                        • Bấm "Mở SideStore tích hợp" > tab Settings > đăng nhập Apple ID đã ký app.
                        • Vào tab My Apps > bấm "Refresh All" một lần (hoặc bấm "Làm mới ngay" ở trên) khi LocalDevVPN đang bật để xác nhận còn 7 ngày.
                        • Nhớ bật Cho phép Thông báo cho LiveContainer trong Cài đặt iPhone.
                        """
                    )

                    Divider()

                    StepRow(
                        number: "3",
                        title: "Hẹn giờ tự động 100% bằng Phím tắt (Shortcuts)",
                        details: """
                        SideStore 0.7.0 không có mục chọn lịch cố định trong app. Để tự bật VPN và gia hạn đúng giờ mỗi ngày/tuần:
                        • Mở app Phím tắt (Shortcuts) > tab Tự động hóa (Automation) > dấu +.
                        • Chọn Thời gian trong ngày (Time of Day) > chọn giờ & chu kỳ > chọn "Chạy ngay lập tức" (Run Immediately).
                        • Thêm lần lượt 4 tác vụ:
                          1. LocalDevVPN → Connect
                          2. Đợi (Wait) → 3 giây
                          3. LiveContainer → Refresh All Apps
                          4. LocalDevVPN → Disconnect (tùy chọn)
                        """
                    )
                }
                .padding(.vertical, 4)
            } header: {
                Text("Hướng dẫn thiết lập tự động (SideStore 0.7.0)")
            }

            // MARK: - Anisette Server
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Anisette Server khuyên dùng:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(defaultAnisetteURL)
                            .font(.system(.footnote, design: .monospaced))
                    }
                    Spacer()
                    Button("Sao chép") {
                        UIPasteboard.general.string = defaultAnisetteURL
                        copiedText = defaultAnisetteURL
                        showingCopiedAlert = true
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
            } header: {
                Text("Máy chủ xác thực Anisette")
            }

            // MARK: - Lưu ý quan trọng
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    bulletPoint("Giới hạn iOS:", "iContainer không thể tự bật LocalDevVPN từ bên trong app. Lịch trong app chỉ chạy thành công khi LocalDevVPN đang bật sẵn.")
                    bulletPoint("Phím tắt (Shortcuts):", "Là cách duy nhất trên iOS không jailbreak có thể tự bật LocalDevVPN -> ký lại -> tự tắt VPN đúng giờ.")
                    bulletPoint("Làm mới trong nền:", "Bật Làm mới ứng dụng trong nền và Thông báo cho LiveContainer trong Cài đặt iPhone.")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            } header: {
                Text("Lưu ý quan trọng")
            }
        }
        .navigationTitle("Tự động làm mới")
        .alert("Đã sao chép vào bộ nhớ tạm", isPresented: $showingCopiedAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(copiedText)
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    private func formatDate(_ date: Date?) -> String {
        guard let date else { return "Chưa có" }
        return Self.dateFormatter.string(from: date)
    }

    private func openSideStore() {
        if UserDefaults.sideStoreExist() {
            LCUtils.openSideStore()
        } else if UIApplication.shared.canOpenURL(sideStoreSchemeURL) {
            UIApplication.shared.open(sideStoreSchemeURL)
        } else if UIApplication.shared.canOpenURL(sideStoreBackupSchemeURL) {
            UIApplication.shared.open(sideStoreBackupSchemeURL)
        } else if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(settingsURL)
        }
    }

    @ViewBuilder
    private func bulletPoint(_ title: String, _ desc: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•")
                .bold()
            Text("**\(title)** \(desc)")
        }
    }
}

private struct StepRow: View {
    let number: String
    let title: String
    let details: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.blue)
                    .frame(width: 24, height: 24)
                Text(number)
                    .font(.caption2.bold())
                    .foregroundColor(.white)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.footnote.bold())
                Text(details)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }
}

// MARK: - Backwards Compatibility Aliases
typealias LCLocalVPNView = LCAutoRefreshView
typealias IContainerVPNView = LCAutoRefreshView
