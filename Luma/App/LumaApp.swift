import SwiftData
import SwiftUI

@main
struct LumaApp: App {
    @State private var security = SecurityManager()
    @State private var privacyShield = PrivacyShieldManager()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(security)
                .environment(privacyShield)
        }
        .modelContainer(for: [User.self, Device.self, Friend.self, Conversation.self, Message.self, MessageTombstone.self, Attachment.self, UserPresence.self, Reaction.self, SearchIndexEntry.self, V4PendingEvent.self, SessionKey.self, PreKeyMetadata.self, ChainState.self, V4SessionMetadata.self, V4DeviceMetadata.self, RemoteSyncCheckpoint.self, RemoteDeviceTrust.self, OutgoingMessageQueueItem.self, CleanupState.self])
    }
}

struct RootView: View {
    @AppStorage("privacyOnboardingCompleted") private var privacyOnboardingCompleted = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var modelContext
    @Environment(SecurityManager.self) private var security
    @Environment(PrivacyShieldManager.self) private var privacyShield
    @Query private var users: [User]
    @State private var privacyNotice: String?

    private var activeUser: User? { users.first { $0.userID == security.activeUserID } }

    var body: some View {
        ZStack {
        Group {
            if !privacyOnboardingCompleted {
                PrivacyOnboardingView {
                    privacyOnboardingCompleted = true
                }
            } else {
            switch security.phase {
            case .loading: ProgressView("正在打开 Luma")
            case .registration, .login: AuthenticationView()
            case .setupPIN: PINView(isSetup: true)
            case .locked: PINView(isSetup: false, faceIDEnabled: (try? security.storedFaceIDPreference(for: activeUser)) ?? false)
            case .unlocked:
                if let activeUser { MainTabsView(user: activeUser).id(activeUser.id) }
                else { AuthenticationView() }
            }
            }
        }
        .accessibilityHidden(shouldMask)
        .allowsHitTesting(!shouldMask)
        if shouldMask {
            ContentUnavailableView("内容已隐藏", systemImage: "eye.slash", description: Text("返回应用后可继续查看"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        }
        }
        .task {
            privacyShield.refreshCaptureState()
            if security.phase == .loading { security.restore(users: users, context: modelContext) }
        }
        .onChange(of: scenePhase) { _, phase in
            privacyShield.setScenePhase(phase)
            // The system Face ID prompt can make the scene inactive. Keep the
            // privacy cover up, but invalidate that prompt on actual backgrounding.
            if phase == .background {
                if security.preferences.effectiveBackgroundHide { security.lock() }
                else { security.invalidateDeviceAuthorization() }
            } else if phase == .inactive && !security.evaluatingBiometrics && security.preferences.effectiveBackgroundHide {
                security.lock()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
            privacyShield.screenshotObserved(enabled: security.phase == .unlocked && security.preferences.screenshotAlerts)
            if privacyShield.latestEvent != nil {
                privacyNotice = "检测到应用内截图。当前仅在本机提醒；通知对方需等待通信服务接入。"
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
            privacyShield.refreshCaptureState()
            if privacyShield.isCaptured && security.phase == .unlocked && security.preferences.recordingAlerts {
                privacyNotice = "检测到录屏。当前仅在本机提醒。"
            }
        }
        .alert("隐私提醒", isPresented: Binding(get: { privacyNotice != nil }, set: { if !$0 { privacyNotice = nil } })) {
            Button("确认", role: .cancel) { privacyNotice = nil }
        } message: { Text(privacyNotice ?? "") }
        .alert("暂时无法打开 Luma", isPresented: Binding(get: { security.startupError != nil }, set: { if !$0 { security.startupError = nil } })) {
            Button("确认", role: .cancel) { security.startupError = nil }
        } message: { Text("请重新打开应用。如果问题持续，请保留本机数据以便恢复。") }
    }

    private var shouldMask: Bool {
        privacyShield.hidesContent(using: security.preferences)
    }
}

struct MainTabsView: View {
    let user: User
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(SecurityManager.self) private var security
    @State private var scheduler = RemoteSyncScheduler()
    @State private var loginGeneration = UUID()
    @State private var cleanupError: String?

    var body: some View {
        TabView {
            ChatListView(user: user)
                .tabItem { Label("聊天", systemImage: "message.fill") }
            FriendsView(user: user)
                .tabItem { Label("好友", systemImage: "person.2.fill") }
            SettingsView(user: user)
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
        .environment(scheduler)
        .background {
            if scenePhase == .active {
                ForegroundDeadlines(user: user, scheduler: scheduler, cleanupError: $cleanupError)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .remoteLoginChanged)) { note in
            if note.object as? String == user.userID { loginGeneration = UUID() }
        }
        .task(id: scenePhase == .active ? loginGeneration : nil) {
            guard scenePhase == .active else { return }
            await scheduler.run(user: user, context: context, security: security)
        }
        .alert("本机数据清理未完成", isPresented: Binding(
            get: { cleanupError != nil }, set: { if !$0 { cleanupError = nil } }
        )) { Button("确认", role: .cancel) { } } message: { Text(cleanupError ?? "") }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            do { try ChatViewModel(context: context, security: security).cleanAttachmentFiles(for: user) }
            catch { cleanupError = LumaError.message(for: error) }
            if (try? RemoteSessionStore().revocationPending(for: user.userID)) == true {
                do {
                    try await OnlineConnectionViewModel(user: user, context: context,
                        security: security).retryPendingRevocation()
                    if security.activeUserID == user.userID { security.logoutNotice = nil }
                } catch {
                    if security.activeUserID == user.userID {
                        security.logoutNotice = "服务器会话撤销尚未完成；下次联网后请在在线连接中重试。"
                    }
                }
            }
        }
    }
}

/// Observe only this account's queue heads. The repository still checks the device,
/// attempt budget and ordering, even when the system wakes a task late.
private struct ForegroundDeadlines: View {
    let user: User
    let scheduler: RemoteSyncScheduler
    @Binding var cleanupError: String?
    @Query private var conversations: [Conversation]
    @Query private var outgoing: [OutgoingMessageQueueItem]
    @Query private var events: [V4PendingEvent]

    init(user: User, scheduler: RemoteSyncScheduler, cleanupError: Binding<String?>) {
        self.user = user
        self.scheduler = scheduler
        _cleanupError = cleanupError
        let owner = user.id
        _conversations = Query(filter: #Predicate<Conversation> { $0.ownerID == owner })
        var messages = FetchDescriptor<OutgoingMessageQueueItem>(
            predicate: #Predicate { $0.ownerID == owner && ($0.state == "pending" || $0.state == "sending" || $0.state == "failed") },
            sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.id)])
        messages.fetchLimit = 1
        _outgoing = Query(messages)
        let paused = Date.distantFuture
        var mutations = FetchDescriptor<V4PendingEvent>(
            predicate: #Predicate { $0.ownerID == owner && $0.nextAttemptAt < paused },
            sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.eventID)])
        mutations.fetchLimit = 1
        _events = Query(mutations)
    }

    var body: some View {
        let messageRetry = outgoing.first.flatMap { $0.state == "pending" ? $0.nextAttemptAt : nil }
        let eventRetry = events.first?.nextAttemptAt
        ExpirationCleanup(user: user, conversations: conversations, error: $cleanupError)
            .task(id: messageRetry) { await wake(at: messageRetry) }
            .task(id: eventRetry) { await wake(at: eventRetry) }
    }

    private func wake(at deadline: Date?) async {
        // Enqueue wakes the scheduler directly. Schedule future retries only.
        guard let deadline, deadline > .now else { return }
        do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
        catch { return }
        if !Task.isCancelled { scheduler.requestSync() }
    }
}

private struct ExpirationCleanup: View {
    let user: User
    let conversations: [Conversation]
    @Binding var cleanupError: String?
    @Environment(\.modelContext) private var context
    @Environment(SecurityManager.self) private var security
    @Query private var expiring: [Message]

    init(user: User, conversations: [Conversation], error: Binding<String?>) {
        self.user = user
        self.conversations = conversations
        _cleanupError = error
        let ids = conversations.map(\.id)
        var next = FetchDescriptor<Message>(
            predicate: #Predicate { $0.expiresAt != nil && ids.contains($0.conversationID) },
            sortBy: [SortDescriptor(\.expiresAt)])
        next.fetchLimit = 1
        _expiring = Query(next)
    }

    private struct Deadline: Equatable {
        let id: UUID
        let time: Date?
    }

    var body: some View {
        let next = expiring.first.map { Deadline(id: $0.conversationID, time: $0.expiresAt) }
        Color.clear.task(id: next) {
            guard let next, let deadline = next.time else { return }
            while deadline.timeIntervalSinceNow > 0 {
                do { try await Task.sleep(for: .seconds(min(3600, max(0, deadline.timeIntervalSinceNow)))) }
                catch { return }
            }
            guard !Task.isCancelled, security.phase == .unlocked, security.activeUserID == user.userID,
                  let chat = conversations.first(where: { $0.id == next.id }) else { return }
            do { try ChatViewModel(context: context, security: security).purgeExpired(chat) }
            catch { cleanupError = LumaError.message(for: error) }
        }
    }
}

#Preview {
    RootView()
        .environment(SecurityManager())
        .environment(PrivacyShieldManager())
        .modelContainer(for: [User.self, Device.self, Friend.self, Conversation.self, Message.self, MessageTombstone.self, Attachment.self, UserPresence.self, Reaction.self, SearchIndexEntry.self, V4PendingEvent.self, SessionKey.self, PreKeyMetadata.self, ChainState.self, V4SessionMetadata.self, V4DeviceMetadata.self, RemoteSyncCheckpoint.self, RemoteDeviceTrust.self, OutgoingMessageQueueItem.self, CleanupState.self], inMemory: true)
}
