import SwiftData
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import ImageIO

struct ChatListView: View {
    let user: User
    @Environment(\.modelContext) private var context
    @Environment(SecurityManager.self) private var security
    @Query private var allFriends: [Friend]
    @Query private var allConversations: [Conversation]
    @Query private var presences: [UserPresence]
    @State private var latest: [UUID: Message] = [:]
    @State private var changedChats: Set<UUID> = []

    init(user: User) {
        self.user = user
        let ownerID = user.id
        _allFriends = Query(filter: #Predicate { $0.ownerID == ownerID })
        _allConversations = Query(filter: #Predicate { $0.ownerID == ownerID })
    }

    private func refreshSummaries(_ ids: Set<UUID>) {
        guard !ids.isEmpty, security.activeUserID == user.userID else { return }
        let owned = Set(allConversations.map(\.id))
        do {
            let requested = ids.intersection(owned)
            let summaries = try viewModel.latestMessages(in: requested)
            for id in requested { latest[id] = summaries[id] }
        } catch {
            for id in ids { latest[id] = nil }
            errorMessage = LumaError.message(for: error)
        }
    }

    @State private var showingAdd = false
    @State private var showingSearch = false
    @State private var showingFavorites = false
    @State private var chatQuery = ""
    @State private var errorMessage: String?

    private struct ChatRow: Identifiable {
        let friend: Friend
        let conversation: Conversation?
        let last: Message?
        let isProtected: Bool
        var id: UUID { friend.id }
        var pinned: Bool { conversation?.isPinned == true }
    }

    private var chatRows: [ChatRow] {
        var byFriend = [UUID: Conversation]()
        for chat in allConversations where chat.ownerID == user.id && byFriend[chat.friendID] == nil {
            byFriend[chat.friendID] = chat
        }
        let lockAll = security.preferences.privacyModeEnabled && security.preferences.privacyModeLockChats
        return allFriends.filter { $0.ownerID == user.id }.map { friend in
            let chat = byFriend[friend.id]
            return ChatRow(friend: friend, conversation: chat, last: chat.flatMap { latest[$0.id] },
                           isProtected: lockAll || chat?.requiresUnlock == true || chat?.requiresPrivacyShield == true)
        }.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return ($0.last?.timestamp ?? .distantPast) > ($1.last?.timestamp ?? .distantPast)
        }
    }

    private var viewModel: ChatViewModel { ChatViewModel(context: context, security: security) }

    var body: some View {
        let onlineFriends = Set(presences.filter { $0.onlineStatus == .online }.map(\.friendID))
        let rows = chatRows
        let query = chatQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = query.isEmpty ? rows : rows.filter { row in
            !row.isProtected && (security.friendDisplayName(row.friend, context: context)
                .localizedStandardContains(query) || row.friend.userID.localizedStandardContains(query))
        }
        NavigationStack {
            List {
                if rows.isEmpty {
                    ContentUnavailableView {
                        Label("开始聊天", systemImage: "message")
                    } description: {
                        Text("添加好友，发送第一条消息。")
                    } actions: {
                        Button("添加好友") { showingAdd = true }
                            .buttonStyle(.borderedProminent)
                    }
                } else if visible.isEmpty {
                    ContentUnavailableView {
                        Label("没有找到聊天", systemImage: "magnifyingglass")
                    } description: {
                        Text("试试其他昵称或 UserID。")
                    } actions: {
                        Button("清除搜索") { chatQuery = "" }
                    }
                } else {
                    ForEach(visible) { row in
                        let friend = row.friend
                        let profile = try? security.friendProfile(friend, context: context)
                        let name = profile?.displayName ?? "资料不可读取"
                        NavigationLink {
                            ChatDetailView(user: user, friend: friend)
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                AvatarView(name: name, imageData: profile?.avatar)
                                    .overlay(alignment: .bottomTrailing) {
                                        if !row.isProtected && security.preferences.effectiveOnlineStatus &&
                                            onlineFriends.contains(friend.id) && row.conversation?.remoteID == nil {
                                            Circle().fill(.green).frame(width: 11, height: 11).overlay(Circle().stroke(.background, lineWidth: 2))
                                                .accessibilityLabel("在线 · 本地模拟")
                                        }
                                    }
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 5) {
                                        Text(name)
                                            .font(.headline).lineLimit(1)
                                        if row.pinned {
                                            Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.tertiary)
                                                .accessibilityLabel("已置顶")
                                        }
                                    }
                                    Text(preview(for: row))
                                        .font(.subheadline)
                                        .foregroundStyle(row.conversation?.draft != nil && !row.isProtected && security.preferences.effectiveMessagePreviews ? .blue : .secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                VStack(alignment: .trailing, spacing: 7) {
                                    if let date = row.last?.timestamp {
                                        Text(chatListTime(for: date))
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                    if let count = row.conversation?.unreadCount, count > 0 {
                                        Text("\(count)").font(.caption2.bold()).foregroundStyle(.white)
                                            .padding(.horizontal, 7).padding(.vertical, 3).background(.blue, in: Capsule())
                                            .accessibilityLabel("\(count) 条未读")
                                    }
                                }
                            }
                            .padding(.vertical, 3)
                        }
                        .swipeActions(edge: .leading) {
                            if let conversation = row.conversation {
                                Button(conversation.isPinned == true ? "取消置顶" : "置顶") {
                                    do { try viewModel.setPinned(conversation.isPinned != true, for: conversation) }
                                    catch { errorMessage = LumaError.message(for: error) }
                                }.tint(.orange)
                                Button("标记未读") {
                                    do { try viewModel.markUnread(conversation) }
                                    catch { errorMessage = LumaError.message(for: error) }
                                }.tint(.blue)
                            }
                        }
                    }
                }
            }
            .navigationTitle("聊天")
            .onChange(of: Set(allConversations.map(\.id)), initial: true) { old, current in
                latest = latest.filter { current.contains($0.key) }
                refreshSummaries(old == current ? current : current.subtracting(old))
            }
            .onReceive(NotificationCenter.default.publisher(for: ModelContext.willSave, object: context)) { _ in
                let changes = context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray
                changedChats = Set(changes.compactMap { ($0 as? Message)?.conversationID })
            }
            .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave, object: context)) { _ in
                refreshSummaries(changedChats)
                changedChats.removeAll()
            }
            .searchable(text: $chatQuery, prompt: "搜索聊天")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        UserProfileView(user: user)
                    } label: {
                        let profile = try? security.userProfile(user, context: context)
                        AvatarView(name: profile?.nickname ?? user.userID, imageData: profile?.avatar, size: 30)
                    }
                    .accessibilityLabel("个人资料")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button { showingSearch = true } label: { Label("搜索消息与文件", systemImage: "magnifyingglass") }
                        Button { showingFavorites = true } label: { Label("收藏消息", systemImage: "star") }
                    } label: { Label("更多", systemImage: "ellipsis.circle") }
                    Button { showingAdd = true } label: { Label("新聊天", systemImage: "square.and.pencil") }
                }
            }
            .protectedSheet(isPresented: $showingAdd) { AddFriendView(user: user) }
            .protectedSheet(isPresented: $showingSearch) {
                NavigationStack {
                    LocalSearchView(user: user)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showingSearch = false } } }
                }
            }
            .protectedSheet(isPresented: $showingFavorites) { NavigationStack { FavoriteMessagesView(user: user) } }
            .alert("操作失败", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("确认", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }

    private func chatListTime(for date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(date) { return "昨天" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    private func preview(for row: ChatRow) -> String {
        guard let conversation = row.conversation else { return "暂无消息" }
        if row.isProtected { return "已保护的聊天" }
        if !security.preferences.effectiveMessagePreviews { return "消息预览已关闭" }
        if conversation.draft != nil { return "草稿 · 已保存" }
        guard let message = row.last, message.isContentAvailable else { return "暂无消息" }
        switch message.type {
        case .text: return viewModel.visibleContent(for: message)
        case .image: return "[图片]"
        case .file: return "[文件]"
        case .voice: return "[语音]"
        }
    }
}

struct ChatDetailView: View {
    let user: User
    let friend: Friend
    @Query private var matches: [Conversation]
    @State private var limit = 60

    init(user: User, friend: Friend) {
        self.user = user
        self.friend = friend
        let owner = user.id, peer = friend.id
        _matches = Query(filter: #Predicate { $0.ownerID == owner && $0.friendID == peer })
    }

    var body: some View {
        if let chat = matches.first {
            ChatThread(user: user, friend: friend, chatID: chat.id, limit: limit) {
                limit += 60
            }
            .id(chat.id)
        } else {
            ContentUnavailableView("聊天不可用", systemImage: "bubble.left",
                                   description: Text("请返回好友列表确认联系人状态。"))
        }
    }
}

private struct ChatThread: View {
    let user: User
    let friend: Friend
    @Environment(\.modelContext) private var context
    @Environment(SecurityManager.self) private var security
    @Environment(PrivacyShieldManager.self) private var privacyShield
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query private var conversations: [Conversation]
    @Query private var allFriends: [Friend]
    @Query private var presences: [UserPresence]
    @Query private var page: [Message]
    let chatID: UUID
    let limit: Int
    let loadOlder: () -> Void

    init(user: User, friend: Friend, chatID: UUID, limit: Int, loadOlder: @escaping () -> Void) {
        self.user = user
        self.friend = friend
        self.chatID = chatID
        self.limit = limit
        self.loadOlder = loadOlder
        let ownerID = user.id, friendID = friend.id
        _conversations = Query(filter: #Predicate { $0.ownerID == ownerID })
        _allFriends = Query(filter: #Predicate { $0.ownerID == ownerID })
        _presences = Query(filter: #Predicate { $0.friendID == friendID })
        _outgoingItems = Query(filter: #Predicate { $0.ownerID == ownerID })
        _pendingEvents = Query(filter: #Predicate { $0.ownerID == ownerID })
        var fetch = FetchDescriptor<Message>(predicate: #Predicate {
            $0.conversationID == chatID && (!$0.deletedLocally || $0.deletedForEveryone)
        }, sortBy: [SortDescriptor(\.timestamp, order: .reverse), SortDescriptor(\.id, order: .reverse)])
        fetch.fetchLimit = limit + 1
        _page = Query(fetch)
    }
    @Query private var outgoingItems: [OutgoingMessageQueueItem]
    @Query private var pendingEvents: [V4PendingEvent]
    @State private var draft = ""
    @FocusState private var composerFocused: Bool
    @State private var replyTo: Message?
    @State private var deleting: Message?
    @State private var confirmingClear = false
    @State private var clearRequested = false
    @State private var showingActions = false
    @State private var showingInfo = false
    @State private var showingSecurity = false
    @State private var featureNote: String?
    @State private var editing: Message?
    @State private var forwarding: Message?
    @State private var editText = ""
    @State private var chatUnlocked = false
    @State private var chatPIN = ""
    @State private var typingStatus: TypingStatus = .idle
    @State private var draftLoaded = false
    @State private var onlineMode = false
    @Environment(RemoteSyncScheduler.self) private var syncScheduler
    @State private var savingDraft: Task<Void, Never>?
    @State private var draftDirty = false
    @State private var opening: AttachmentRequest?
    @State private var initializedMode = false
    @State private var visible = false
    @State private var selectedAttachmentPhoto: PhotosPickerItem?
    @State private var showingPhotoPicker = false
    @State private var importingAttachment: MessageType = .file
    @State private var showingFileImporter = false
    @State private var attachmentPreview: AttachmentPreview?
    @State private var sendingAttachment = false
    @Environment(\.scenePhase) private var scenePhase

    private var viewModel: ChatViewModel { ChatViewModel(context: context, security: security) }

    private var conversation: Conversation? { conversations.first { $0.id == chatID && $0.friendID == friend.id } }
    private var messages: [Message] {
        page.prefix(limit).reversed().filter { $0.isContentAvailable || $0.deletedForEveryone }
    }
    private var needsChatUnlock: Bool { conversation?.requiresUnlock == true || conversation?.requiresPrivacyShield == true || (security.preferences.privacyModeEnabled && security.preferences.privacyModeLockChats) }
    private var canViewChat: Bool { conversation != nil && (!needsChatUnlock || chatUnlocked) }
    private var chatActive: Bool {
        visible && scenePhase == .active && security.phase == .unlocked && security.activeUserID == user.userID && canViewChat &&
        !privacyShield.hidesContent(using: security.preferences)
    }
    private var presence: UserPresence? { presences.first { $0.friendID == friend.id } }

    private var conversationView: some View {
        Group {
            if canViewChat { chatContent }
            else { chatUnlockView }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button { if canViewChat { showingInfo = true } } label: {
                    let profile = try? security.friendProfile(friend, context: context)
                    let name = profile?.displayName ?? "资料不可读取"
                    HStack(spacing: 8) {
                        AvatarView(name: name, imageData: profile?.avatar, size: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(name).font(.headline).lineLimit(1)
                            if !onlineMode && typingStatus == .typing && canViewChat { Text("正在输入 · 本地演示").font(.caption2).foregroundStyle(.secondary) }
                            else if !onlineMode && canViewChat && security.preferences.effectiveOnlineStatus && presence?.onlineStatus == .online { Text("在线 · 本地模拟").font(.caption2).foregroundStyle(.green) }
                            else if !onlineMode && canViewChat && security.preferences.effectiveLastSeen && presence?.onlineStatus == .offline, let lastSeen = presence?.lastSeenAt { Text("最后在线 \(lastSeen, style: .relative) · 本地模拟").font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("查看聊天详情")
            }
            ToolbarItem(placement: .topBarTrailing) {
                if canViewChat {
                    Menu {
                        Button { showingInfo = true } label: { Label("聊天信息", systemImage: "info.circle") }
                        if onlineMode || viewModel.onlineAvailable(for: user) {
                            Button {
                                replyTo = nil
                                onlineMode.toggle()
                            } label: {
                                Label(onlineMode ? "切换到本地聊天" : "切换到在线密文聊天",
                                      systemImage: onlineMode ? "iphone" : "network.badge.shield.half.filled")
                            }.disabled(sendingAttachment)
                        }
                        if onlineMode {
                            Button { syncScheduler.requestSync() } label: {
                                Label("同步线上消息", systemImage: "arrow.clockwise")
                            }.disabled(syncScheduler.isSyncing)
                        }
                    } label: { Image(systemName: "info.circle") }
                }
            }
        }
    }

    private var attachmentPicker: some View {
        conversationView
        .protectedSheet(isPresented: $showingActions) { AttachmentActionsView(onlineMode: onlineMode, onSimulate: { type in
            showingActions = false
            addSimulated(type)
        }, onPick: { type in
            showingActions = false
            if type == .image { showingPhotoPicker = true }
            else { importingAttachment = type; showingFileImporter = true }
        }) }
        .photosPicker(isPresented: $showingPhotoPicker, selection: $selectedAttachmentPhoto, matching: .images)
        .onChange(of: selectedAttachmentPhoto) { _, item in
            guard let item, !sendingAttachment, chatActive else { return }
            let generation = security.authorizationGeneration
            sendingAttachment = true
            Task {
                defer { selectedAttachmentPhoto = nil; sendingAttachment = false }
                do {
                    guard let image = try await item.loadTransferable(type: ImportedPhoto.self),
                          security.authorizationGeneration == generation else {
                        throw V4AttachmentError.invalidDescriptor
                    }
                    try await sendAttachment(image.data, name: "image", type: .image)
                } catch { if chatActive { featureNote = LumaError.message(for: error) } }
            }
        }
        .fileImporter(isPresented: $showingFileImporter,
            allowedContentTypes: importingAttachment == .voice ? [.audio] : [.item]) { result in
            let type = importingAttachment
            switch result {
            case .failure(let error): featureNote = LumaError.message(for: error)
            case .success(let url):
                guard !sendingAttachment, chatActive else { return }
                let generation = security.authorizationGeneration
                sendingAttachment = true
                Task {
                    defer { sendingAttachment = false }
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try await AttachmentReader.read(url)
                        guard generation == security.authorizationGeneration else { return }
                        try await sendAttachment(data, name: url.lastPathComponent, type: type)
                    } catch { if chatActive { featureNote = LumaError.message(for: error) } }
                }
            }
        }
    }

    private var chatSheets: some View {
        attachmentPicker
        .protectedSheet(item: $attachmentPreview) { AttachmentPreviewView(preview: $0) }
        .protectedSheet(isPresented: $showingInfo, onDismiss: {
            if clearRequested { clearRequested = false; confirmingClear = true }
        }) { ChatInfoView(user: user, friend: friend, conversation: conversation,
                         onlineMode: onlineMode, typingStatus: $typingStatus, onClear: { clearRequested = true }) }
        .protectedSheet(isPresented: $showingSecurity) {
            ChatSecurityView(user: user, friend: friend, conversation: conversation, onlineMode: onlineMode)
        }
        .protectedSheet(item: $editing, onDismiss: { editText = "" }) { message in
            NavigationStack {
                Form { TextField("编辑消息", text: $editText, axis: .vertical).lineLimit(3...8) }
                    .navigationTitle("编辑消息")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("取消") { editing = nil } }
                        ToolbarItem(placement: .confirmationAction) { Button("保存") {
                            guard canMutate(message) else {
                                editing = nil
                                featureNote = "消息状态已变化，请稍后重试。"
                                return
                            }
                            if message.transportEncryptionVersion == 4, let conversation {
                                let text = editText
                                Task {
                                    do { try await viewModel.editOnlineText(text, message: message, user: user,
                                        friend: friend, conversation: conversation); editing = nil }
                                    catch { featureNote = LumaError.message(for: error) }
                                }
                            } else {
                                do { try viewModel.edit(message, text: editText); editing = nil }
                                catch { featureNote = LumaError.message(for: error) }
                            }
                        }.disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
                    }
            }
        }
        .protectedSheet(item: $forwarding) { message in
            NavigationStack {
                List {
                    ForEach(conversations.filter { $0.ownerID == user.id && $0.id != conversation?.id }) { target in
                        if let recipient = allFriends.first(where: { $0.id == target.friendID }) {
                            Button(security.friendDisplayName(recipient, context: context)) {
                                do { try viewModel.forward(message, to: target); forwarding = nil }
                                catch { featureNote = LumaError.message(for: error) }
                            }
                        }
                    }
                }
                .navigationTitle("转发到本地聊天")
                .toolbar { Button("取消") { forwarding = nil } }
            }
        }
    }

    private var chatDialogs: some View {
        chatSheets
        .confirmationDialog("删除消息", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { message in
            Button("仅从本机删除", role: .destructive) { delete(message, forEveryone: false) }
            if message.isMine, canMutate(message) {
                Button(message.transportEncryptionVersion == 4 ? "通知其他设备删除" : "在本机标记为已删除",
                       role: .destructive) { delete(message, forEveryone: true) }
            }
            Button("取消", role: .cancel) { }
        } message: { message in
            Text(message.transportEncryptionVersion == 4 && message.isMine && canMutate(message)
                ? "通知其他设备删除时，无法保证清除对方已下载的副本。" : "仅清理此设备的数据，不会影响其他设备。")
        }
        .confirmationDialog("清空此设备上的聊天记录？", isPresented: $confirmingClear) {
            Button("清空聊天记录", role: .destructive) { clearLocalChat() }
            Button("取消", role: .cancel) { }
        } message: { Text("不会撤回其他设备已收到的消息。此操作无法撤销。") }
        .alert("提示", isPresented: Binding(get: { featureNote != nil }, set: { if !$0 { featureNote = nil } })) {
            Button("确认", role: .cancel) { featureNote = nil }
        } message: { Text(featureNote ?? "") }
    }

    var body: some View {
        chatDialogs
        .onAppear {
            visible = true
            updateVisiblePrivacyShield()
            if !initializedMode, let conversation {
                do { onlineMode = try conversation.remoteID != nil || viewModel.hasOnlineHistory(in: conversation.id) }
                catch { onlineMode = true; featureNote = LumaError.message(for: error) }
                initializedMode = true
            }
            loadDraftIfAllowed(); markVisibleRead()
        }
        .onDisappear {
            visible = false
            opening = nil
            persistDraft()
            privacyShield.setVisibleConversation(nil, protected: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .willEndLumaAuthorization)) { _ in persistDraft() }
        .onChange(of: conversation?.requiresPrivacyShield) { _, _ in
            resetChatAccess()
            updateVisiblePrivacyShield()
        }
        .onChange(of: conversation?.id) { _, _ in loadDraftIfAllowed() }
        // A delayed delivery may sort outside this page. Conversely, paging
        // or receiving another message does not invalidate an open attachment.
        .onChange(of: conversation?.unreadCount) { old, new in
            if (new ?? 0) > (old ?? 0) { markVisibleRead() }
        }
        .onChange(of: attachmentPreview?.message.canStayPresented) { _, available in
            if available == false { attachmentPreview = nil }
        }
        .onChange(of: replyTo?.canStayPresented) { _, available in
            if available == false { replyTo = nil }
        }
        .onChange(of: editing?.canStayPresented) { _, available in
            if available == false { editing = nil; editText = "" }
        }
        .onChange(of: forwarding?.canStayPresented) { _, available in
            if available == false { forwarding = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                loadDraftIfAllowed()
                markVisibleRead()
            } else {
                resetChatAccess()
            }
        }
        .onChange(of: privacyShield.isCaptured) { _, _ in
            if privacyShield.hidesContent(using: security.preferences) { resetChatAccess() }
            else { loadDraftIfAllowed(); markVisibleRead() }
        }
        .onChange(of: conversation?.requiresUnlock) { _, _ in resetChatAccess() }
        .onChange(of: security.preferences.privacyModeEnabled) { _, _ in resetChatAccess() }
        .onChange(of: security.preferences.privacyModeLockChats) { _, _ in resetChatAccess() }
        .onChange(of: onlineMode) { _, enabled in
            if enabled && chatActive { syncScheduler.requestSync() }
        }
    }

    private func updateVisiblePrivacyShield() {
        privacyShield.setVisibleConversation(conversation?.id, protected: conversation?.requiresPrivacyShield == true)
    }

    private func resetChatAccess() {
        persistDraft()
        chatUnlocked = false
        chatPIN = ""
        draftLoaded = false
        draft = ""
        opening = nil
        if needsChatUnlock || security.phase != .unlocked || scenePhase == .background {
            editText = ""
            editing = nil
            forwarding = nil
            replyTo = nil
            attachmentPreview = nil
            showingActions = false
            showingInfo = false
            showingSecurity = false
            deleting = nil
            clearRequested = false
            confirmingClear = false
        }
        loadDraftIfAllowed()
    }

    private var chatUnlockView: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.bubble").font(.largeTitle)
            Text("此聊天已锁定").font(.title3.bold())
            SecureField("6 位 PIN", text: $chatPIN).keyboardType(.numberPad).textContentType(.oneTimeCode)
                .frame(maxWidth: 220).textFieldStyle(.roundedBorder)
            Button("使用 PIN 查看") {
                do { try security.verifyChatPIN(chatPIN); chatPIN = ""; chatUnlocked = true; loadDraftIfAllowed(); markVisibleRead() }
                catch { featureNote = LumaError.message(for: error) }
            }.buttonStyle(.borderedProminent)
            if security.preferences.faceIDEnabled && security.canUseBiometrics() {
                Button("使用 Face ID") {
                    Task { do { try await security.verifyChatBiometrics(); chatUnlocked = true; loadDraftIfAllowed(); markVisibleRead() }
                           catch { featureNote = LumaError.message(for: error) } }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var chatContent: some View {
        VStack(spacing: 0) {
            Button { showingSecurity = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                    Text(onlineMode ? "在线聊天 · 隐私保护已开启" : "仅本机 · 隐私保护已开启")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 8)
            .accessibilityHint("查看此聊天的安全详情")

            if friend.sessionStatus == "identityKeyChanged" {
                Label("好友身份已变化，请前往好友资料重新核对", systemImage: "exclamationmark.shield")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .padding(.horizontal)
            }

            if onlineMode && (outgoingItems.contains { $0.state == "recipientRevoked" } ||
                             pendingEvents.contains { $0.nextAttemptAt == .distantFuture }) {
                Label("部分请求包含已撤销设备，相关发送已暂停。请保留本机数据并核对其他设备的历史记录。", systemImage: "pause.circle")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            } else if onlineMode, let syncError = syncScheduler.errorMessage {
                Label(syncError, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            } else if onlineMode && syncScheduler.isSyncing {
                ProgressView("正在同步消息")
                    .font(.footnote)
                    .padding(.horizontal)
            }

            if opening != nil { ProgressView("正在读取附件").font(.footnote) }
            timeline

            if let replyTo {
                HStack {
                    Image(systemName: "arrowshape.turn.up.left")
                    MessageBodyText(message: replyTo, viewModel: viewModel, quoted: true).lineLimit(1)
                    Spacer()
                    Button { self.replyTo = nil } label: { Image(systemName: "xmark.circle.fill") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
            }
            HStack(alignment: .bottom, spacing: 10) {
                Button { showingActions = true } label: { Image(systemName: "plus.circle.fill").font(.title2) }
                    .disabled(sendingAttachment)
                    .accessibilityLabel("添加内容")
                TextField(onlineMode ? "在线消息" : "本地消息", text: Binding(get: { draft }, set: updateDraft), axis: .vertical)
                    .disabled(!draftLoaded)
                    .focused($composerFocused)
                    .lineLimit(1...5)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 18))
                if sendingAttachment {
                    ProgressView().accessibilityLabel("正在处理附件")
                } else if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if onlineMode {
                        Button {
                            importingAttachment = .voice
                            showingFileImporter = true
                        } label: { Image(systemName: "waveform").font(.title3) }
                            .accessibilityLabel("选择语音文件")
                    }
                } else {
                    Button { sendText() } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .accessibilityLabel("发送")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private var timeline: some View {
        let loaded = messages
        let visibleIDs = Set(loaded.map(\.id))
        let queueStates = Dictionary(outgoingItems.map { ($0.messageID, $0.state) }, uniquingKeysWith: { first, _ in first })
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 9) {
                    if page.count > limit {
                        Button("加载更早的消息") { loadOlder() }
                            .font(.subheadline).padding(.vertical, 8)
                    }
                    if loaded.isEmpty {
                        ContentUnavailableView {
                            Label("还没有消息", systemImage: "bubble.left.and.bubble.right")
                        } description: {
                            Text(onlineMode ? "核对好友身份后即可发送在线消息。" : "本地聊天仅保存在这台设备。")
                        } actions: {
                            Button("输入消息") { composerFocused = true }
                        }.padding(.top, 48)
                    }
                    TimelineMetadata(messages: loaded, chatID: chatID) { quotedByID, reactionsByID in
                      ForEach(loaded) { message in
                        MessageRow(message: message, viewModel: viewModel,
                            quotedMessage: message.replyToID.flatMap { quotedByID[$0] },
                            reactions: reactionsByID[message.id] ?? [],
                            transmitting: syncScheduler.isSyncing && queueStates[message.id] == "sending",
                            queueState: queueStates[message.id],
                            showReadReceipts: security.preferences.readReceipts,
                            onReplyTap: {
                                guard let id = message.replyToID else { return }
                                if visibleIDs.contains(id) {
                                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(id, anchor: .center) }
                                } else { featureNote = "原消息不在当前范围内，请加载更早的消息。" }
                            },
                            onOpen: { openAttachment(message) },
                            onRetry: {
                                Task {
                                    do { try await viewModel.retryFailedOnline(message.id, user: user) }
                                    catch { featureNote = LumaError.message(for: error) }
                                }
                            })
                            .contextMenu { messageActions(for: message) }
                            .id(message.id)
                      }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: loaded.last?.id) { _, id in
                guard let id, loaded.last?.isMine == true else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    proxy.scrollTo(id, anchor: .bottom)
                }
            }
        }
    }

    private func openAttachment(_ message: Message) {
        guard chatActive, opening == nil else { return }
        let request = AttachmentRequest(messageID: message.id)
        opening = request
        Task {
            defer { if opening == request { opening = nil } }
            guard opening == request, chatActive, message.canStayPresented else { return }
            do {
                let result = try await viewModel.downloadOnlineAttachment(message, user: user)
                guard chatActive, opening == request, message.canStayPresented else { return }
                attachmentPreview = AttachmentPreview(message: message, data: result.0, name: result.1, type: result.2)
            } catch { if chatActive, opening == request { featureNote = LumaError.message(for: error) } }
        }
    }

    private func isPending(_ message: Message) -> Bool {
        outgoingItems.contains { $0.messageID == message.id } || pendingEvents.contains { $0.messageID == message.id }
    }

    private func canMutate(_ message: Message) -> Bool {
        guard chatActive, message.isContentAvailable, !isPending(message) else { return false }
        guard let version = message.transportEncryptionVersion else { return true }
        return version == 4 && onlineMode && conversation?.remoteID != nil
    }

    @ViewBuilder
    private func messageActions(for message: Message) -> some View {
        if message.isContentAvailable {
            if canMutate(message) {
                ForEach(["👍", "❤️", "😂", "‼️"], id: \.self) { emoji in
                    Button(emoji) { react(emoji, to: message) }
                }
            }
            if !onlineMode {
                Button {
                    replyTo = message
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: { Label("回复", systemImage: "arrowshape.turn.up.left") }
            }
            if message.type == .text {
                Button {
                    do {
                        UIPasteboard.general.setItems(
                            [[UTType.utf8PlainText.identifier: try viewModel.displayContent(for: message)]],
                            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                    } catch { featureNote = LumaError.message(for: error) }
                } label: { Label("复制", systemImage: "doc.on.doc") }
                if message.isMine && canMutate(message) {
                    Button {
                        do {
                            editText = try viewModel.displayContent(for: message)
                            editing = message
                        } catch { featureNote = LumaError.message(for: error) }
                    } label: { Label("编辑", systemImage: "pencil") }
                }
            }
            Button {
                do { try viewModel.setFavorite(message.isFavorite != true, for: message) }
                catch { featureNote = LumaError.message(for: error) }
            } label: {
                Label(message.isFavorite == true ? "取消收藏" : "收藏",
                      systemImage: message.isFavorite == true ? "star.slash" : "star")
            }
            Button(role: .destructive) { deleting = message } label: { Label("删除", systemImage: "trash") }
                .disabled(isPending(message))
            if message.type == .text {
                Button { forwarding = message } label: { Label("转发到本地聊天", systemImage: "arrowshape.turn.up.right") }
            }
        }
    }

    private func react(_ emoji: String, to message: Message) {
        guard canMutate(message), let conversation else { return }
        if message.transportEncryptionVersion == 4 {
            Task {
                do { try await viewModel.reactOnline(emoji, to: message, user: user,
                                                     friend: friend, conversation: conversation) }
                catch { featureNote = LumaError.message(for: error) }
            }
        } else {
            do { try viewModel.react(emoji, to: message) }
            catch { featureNote = LumaError.message(for: error) }
        }
    }

    private func updateDraft(_ text: String) {
        guard chatActive, draftLoaded, conversation != nil else { return }
        guard text != draft else { return }
        draft = text
        draftDirty = true
        savingDraft?.cancel()
        if text.isEmpty { persistDraft(); return }
        savingDraft = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            persistDraft()
        }
    }

    private func persistDraft() {
        savingDraft?.cancel()
        savingDraft = nil
        guard draftDirty, draftLoaded, let conversation, security.phase == .unlocked,
              security.activeUserID == user.userID else { return }
        do {
            try viewModel.saveDraft(draft, in: conversation)
            draftDirty = false
        } catch { featureNote = LumaError.message(for: error) }
    }

    private func loadDraftIfAllowed() {
        guard chatActive, let conversation, !draftLoaded else { return }
        do { draft = try viewModel.draft(in: conversation); draftLoaded = true }
        catch { featureNote = LumaError.message(for: error) }
    }

    private func sendText() {
        guard chatActive, draftLoaded else { return }
        if onlineMode {
            guard let conversation else { featureNote = "请先建立本地聊天"; return }
            do {
                try viewModel.sendOnlineText(draft, user: user, friend: friend, conversation: conversation)
                savingDraft?.cancel()
                draftDirty = false
                draft = ""
                replyTo = nil
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                syncScheduler.requestSync()
            } catch { featureNote = LumaError.message(for: error) }
            return
        }
        do {
            if try viewModel.sendText(draft, in: conversation, replyingTo: replyTo) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                updateDraft(""); replyTo = nil
            }
        } catch { featureNote = LumaError.message(for: error) }
    }

    private func addSimulated(_ type: MessageType) {
        guard !onlineMode, chatActive else { return }
        do {
            try viewModel.sendPlaceholder(type, in: conversation)
        } catch { featureNote = LumaError.message(for: error) }
    }

    private func sendAttachment(_ data: Data, name: String, type: MessageType) async throws {
        guard onlineMode, chatActive, let conversation else { throw V4AttachmentError.invalidDescriptor }
        try await viewModel.sendOnlineAttachment(data, name: name, type: type,
            user: user, friend: friend, conversation: conversation) {
                guard chatActive, onlineMode else { throw CancellationError() }
            }
        syncScheduler.requestSync()
    }

    private func clearLocalChat() {
        guard chatActive, let conversation else { return }
        let history: [Message]
        do { history = try viewModel.history(in: conversation.id) }
        catch { featureNote = LumaError.message(for: error); return }
        let messageIDs = Set(history.map(\.id))
        guard !outgoingItems.contains(where: { messageIDs.contains($0.messageID) }),
              !pendingEvents.contains(where: { messageIDs.contains($0.messageID) }) else {
            featureNote = "仍有待同步内容，请等待发送完成后再清空本机记录。"
            return
        }
        do {
            for message in history {
                if message.deleted {
                    // A remote deletion tombstone remains for sync, but clearing this device hides it.
                    message.deletedForEveryone = false
                } else {
                    try viewModel.delete(message, forEveryone: false)
                }
            }
            try context.save()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch { featureNote = LumaError.message(for: error) }
    }

    private func delete(_ deleting: Message, forEveryone: Bool) {
        guard chatActive, deleting.isContentAvailable, !isPending(deleting), !forEveryone || canMutate(deleting) else {
            featureNote = "消息状态已变化，请稍后重试。"
            return
        }
        if forEveryone && deleting.transportEncryptionVersion == 4 {
            Task {
                do { try await viewModel.deleteOnline(deleting, user: user) }
                catch { featureNote = LumaError.message(for: error) }
            }
            return
        }
        do { try viewModel.delete(deleting, forEveryone: forEveryone) }
        catch { featureNote = LumaError.message(for: error) }
    }

    private func markVisibleRead() {
        guard chatActive, let conversation else { return }
        // The composer mode controls new sends, not existing v4 receipts.
        if conversation.remoteID != nil {
            let generation = security.authorizationGeneration
            Task {
                guard chatActive, generation == security.authorizationGeneration,
                      self.conversation === conversation else { return }
                do {
                    try await viewModel.markOnlineRead(conversation, user: user)
                } catch {
                    if chatActive, generation == security.authorizationGeneration {
                        featureNote = LumaError.message(for: error)
                    }
                }
            }
            return
        }
        do {
            try viewModel.markRead(conversation)
        } catch { featureNote = LumaError.message(for: error) }
    }
}

// Observe metadata once for the visible page and its referenced messages.
// The query stores models only; plaintext remains confined to MessageBodyText.
private struct TimelineMetadata<Content: View>: View {
    @Query private var quotedMessages: [Message]
    @Query private var reactions: [Reaction]
    let content: ([UUID: Message], [UUID: [String]]) -> Content

    init(messages: [Message], chatID: UUID,
         @ViewBuilder content: @escaping ([UUID: Message], [UUID: [String]]) -> Content) {
        let messageIDs = messages.map(\.id)
        let replyIDs = Array(Set(messages.compactMap(\.replyToID)))
        _quotedMessages = Query(filter: #Predicate {
            $0.conversationID == chatID && replyIDs.contains($0.id)
        })
        _reactions = Query(filter: #Predicate { messageIDs.contains($0.messageID) })
        self.content = content
    }

    var body: some View {
        let quotedByID = Dictionary(uniqueKeysWithValues: quotedMessages.map { ($0.id, $0) })
        let reactionsByID = reactions.reduce(into: [UUID: [String]]()) { result, reaction in
            result[reaction.messageID, default: []].append(reaction.emoji)
        }
        content(quotedByID, reactionsByID)
    }
}

private struct ReactionSummary: View {
    let emoji: [String]

    var body: some View {
        if !emoji.isEmpty {
            Text(emoji.joined(separator: " "))
                .font(.caption)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                .accessibilityLabel("回应：\(emoji.joined(separator: "、"))")
        }
    }
}

// Keep decryption outside the view that owns the changing composer and
// action closures. SwiftData changes still invalidate the text itself.
private struct MessageBodyText: View {
    let message: Message
    let viewModel: ChatViewModel
    var quoted = false

    var body: some View {
        let value = message.isContentAvailable ? viewModel.visibleContent(for: message) : "原消息已删除"
        Text(quoted ? "回复：\(value)" : value)
    }
}

private struct MessageRow: View {
    let message: Message
    let viewModel: ChatViewModel
    let quotedMessage: Message?
    let reactions: [String]
    let transmitting: Bool
    let queueState: String?
    let showReadReceipts: Bool
    let onReplyTap: () -> Void
    let onOpen: () -> Void
    let onRetry: () -> Void

    var body: some View {
        HStack {
            if message.isMine { Spacer(minLength: 50) }
            VStack(alignment: message.isMine ? .trailing : .leading, spacing: 4) {
              VStack(alignment: .leading, spacing: 5) {
                if message.isContentAvailable, let origin = message.forwardedFrom { Text(origin).font(.caption2).opacity(0.8) }
                if message.isContentAvailable, message.replyToID != nil {
                    Button(action: onReplyTap) {
                        HStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 2).frame(width: 3)
                            if let quotedMessage {
                                MessageBodyText(message: quotedMessage, viewModel: viewModel, quoted: true)
                                    .lineLimit(2).multilineTextAlignment(.leading)
                            } else {
                                Text("原消息不可用")
                            }
                        }
                        .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .opacity(0.8)
                }
                if !message.isContentAvailable {
                    Label("消息已删除", systemImage: "trash")
                } else {
                switch message.type {
                case .text: MessageBodyText(message: message, viewModel: viewModel)
                case .image:
                    if message.transportEncryptionVersion == 4 { Button(action: onOpen) { Label("打开图片", systemImage: "photo") } }
                    else { Label(viewModel.visibleContent(for: message), systemImage: "photo") }
                case .file:
                    if message.transportEncryptionVersion == 4 { Button(action: onOpen) { Label("打开文件", systemImage: "doc") } }
                    else { Label(viewModel.visibleContent(for: message), systemImage: "doc") }
                case .voice:
                    if message.transportEncryptionVersion == 4 { Button(action: onOpen) { Label("播放语音", systemImage: "waveform") } }
                    else { Label(viewModel.visibleContent(for: message), systemImage: "waveform") }
                }
                }
                if message.isContentAvailable && message.editedAt != nil { Text("已编辑").font(.caption2).opacity(0.75) }
              }
              .font(.body)
              .padding(.horizontal, 14).padding(.vertical, 9)
              .foregroundStyle(message.isMine ? Color.white : Color.primary)
              .background(message.isMine ? Color.blue : Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 18))
              if message.isContentAvailable { ReactionSummary(emoji: reactions) }
              HStack(spacing: 5) {
                  Text(message.timestamp, format: .dateTime.hour().minute())
                  if message.isMine && message.isContentAvailable {
                      if message.transportEncryptionVersion == nil {
                          Text("仅本机")
                      } else {
                      switch message.deliveryStatus {
                      case .sending:
                          if transmitting {
                              ProgressView().controlSize(.mini)
                              Text(message.type == .text ? "发送中" : "正在发送附件")
                          } else { Text("待发送") }
                      case .failed:
                          switch queueState {
                          case "attachmentLost": Button("缺少原密文 · 重试原请求", action: onRetry)
                          case "attachmentUnavailable": Button("附件关联失败 · 重新确认", action: onRetry)
                          case "awaitingAcceptance": Button("查询发送确认", action: onRetry)
                          case "failed": Button("发送失败 · 重试", action: onRetry)
                          case "identityChanged", "recipientRevoked": Text("发送已暂停")
                          default: Text("未确认发送")
                          }
                      case .sent: Text("已发送")
                      case .delivered: Text("已送达")
                      case .read:
                          if showReadReceipts, let date = message.readAt {
                              Text("已读"); Text(date, format: .dateTime.hour().minute())
                          } else { Text("已发送") }
                      }
                      if message.deliveryStatus != .failed &&
                          (queueState == "failed" || queueState == "attachmentUnavailable" ||
                           queueState == "attachmentLost" || queueState == "awaitingAcceptance") {
                          Button("重试确认", action: onRetry)
                      }
                      }
                  }
              }
              .font(.caption2).foregroundStyle(.secondary)
            }
            if !message.isMine { Spacer(minLength: 50) }
        }
    }
}

private struct AttachmentActionsView: View {
    let onlineMode: Bool
    let onSimulate: (MessageType) -> Void
    let onPick: (MessageType) -> Void
    var body: some View {
        NavigationStack {
            List {
                Button { onlineMode ? onPick(.image) : onSimulate(.image) } label: { Label("图片", systemImage: "photo") }
                Button { onlineMode ? onPick(.file) : onSimulate(.file) } label: { Label("文件", systemImage: "doc") }
                Button { onlineMode ? onPick(.voice) : onSimulate(.voice) } label: { Label("语音", systemImage: "waveform") }
            }
            .navigationTitle("添加内容")
            .navigationBarTitleDisplayMode(.inline)
            .presentationDetents([.medium])
            .safeAreaInset(edge: .bottom) { Text(onlineMode ? "先在本机加密，再上传密文附件。语音可从文件中选择。" : "图片、文件和语音当前创建本地模拟消息。")
                .font(.caption).foregroundStyle(.secondary).padding() }
        }
    }
}

struct ImportedPhoto: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            ImportedPhoto(data: try await AttachmentReader.read(file.file))
        }
    }
}

private extension Message {
    var canStayPresented: Bool { modelContext != nil && !isDeleted && isContentAvailable }
}

private struct AttachmentRequest: Equatable {
    let id = UUID()
    let messageID: UUID
}

private struct AttachmentPreview: Identifiable {
    let id = UUID()
    let message: Message
    let data: Data
    let name: String
    let type: MessageType
}

private struct AttachmentDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw V4AttachmentError.invalidDescriptor }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct AttachmentPreviewView: View {
    let preview: AttachmentPreview
    @Environment(\.dismiss) private var dismiss
    @State private var exporting = false
    @State private var imageZoomed = false
    @State private var thumbnail: UIImage?
    @State private var decoding = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var player: AVAudioPlayer?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                switch preview.type {
                case .image:
                    if let image = thumbnail {
                        ScrollView([.horizontal, .vertical]) {
                            Image(uiImage: image)
                                .resizable().scaledToFit()
                                .scaleEffect(imageZoomed ? 1.6 : 1)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .onTapGesture { toggleZoom() }
                                .accessibilityLabel(imageZoomed ? "缩小图片" : "放大图片")
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { toggleZoom() }
                        }
                    } else if decoding { ProgressView("正在读取图片") }
                    else { ContentUnavailableView("图片无法显示", systemImage: "photo.badge.exclamationmark") }
                case .voice:
                    VStack(spacing: 16) {
                        Image(systemName: "waveform").font(.largeTitle)
                        Button("播放语音") {
                            do {
                                player = try AVAudioPlayer(data: preview.data)
                                if player?.play() != true { errorMessage = "语音文件无法播放。" }
                            } catch { errorMessage = "语音文件无法播放。" }
                        }
                    }
                case .file:
                    VStack(spacing: 12) {
                        Image(systemName: "doc").font(.largeTitle)
                        Text(preview.name)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(preview.data.count),
                                                       countStyle: .file)).foregroundStyle(.secondary)
                        Button("导出解密文件") { exporting = true }
                    }
                case .text: EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(preview.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
        }
        .fileExporter(isPresented: $exporting, document: AttachmentDocument(data: preview.data),
                      contentType: UTType(filenameExtension: URL(fileURLWithPath: preview.name).pathExtension) ?? .data,
                      defaultFilename: preview.name) { result in
            if case .failure = result { errorMessage = "导出失败。" }
        }
        .task(id: preview.id) {
            guard preview.type == .image else { return }
            let image = await Self.downsample(preview.data)
            guard !Task.isCancelled else { return }
            thumbnail = image
            decoding = false
        }
        .onDisappear { player?.stop(); player = nil; imageZoomed = false; thumbnail = nil }
        .alert("附件", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("确认", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }
    private func toggleZoom() {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { imageZoomed.toggle() }
    }

    nonisolated private static func downsample(_ data: Data) async -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

}

private struct ChatInfoView: View {
    let user: User
    let friend: Friend
    let conversation: Conversation?
    let onlineMode: Bool
    @Binding var typingStatus: TypingStatus
    let onClear: () -> Void
    @Environment(\.modelContext) private var context
    @Environment(SecurityManager.self) private var security
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ProfileHeaderView(name: security.friendDisplayName(friend, context: context),
                                      subtitle: "@\(friend.userID)",
                                      imageData: security.friendAvatar(friend, context: context))
                }
                Section {
                    NavigationLink { FriendProfileView(friend: friend) } label: { Label("好友资料", systemImage: "person.crop.circle") }
                    if let conversation {
                        NavigationLink { LocalSearchView(user: user, conversationID: conversation.id) } label: {
                            Label("搜索聊天内容", systemImage: "magnifyingglass")
                        }
                        NavigationLink { ChatAttachmentsView(user: user, conversation: conversation) } label: {
                            Label("媒体与文件", systemImage: "photo.on.rectangle")
                        }
                    }
                }
                if let conversation {
                    Section("聊天") {
                        Toggle("置顶聊天", isOn: Binding(get: { conversation.isPinned == true }, set: { value in
                            let previous = conversation.isPinned
                            conversation.isPinned = value
                            do { try context.save() } catch {
                                conversation.isPinned = previous
                                errorMessage = LumaError.message(for: error)
                            }
                        }))
                        Button {
                            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                            UIApplication.shared.open(url)
                        } label: { Label("系统通知设置", systemImage: "bell") }
                        Toggle("聊天锁", isOn: Binding(get: { conversation.requiresUnlock ?? false }, set: { value in
                            let previous = conversation.requiresUnlock
                            conversation.requiresUnlock = value
                            save(orRestore: { conversation.requiresUnlock = previous })
                        }))
                        Toggle("敏感聊天保护", isOn: Binding(get: { conversation.requiresPrivacyShield ?? false }, set: { value in
                            let previous = conversation.requiresPrivacyShield
                            conversation.requiresPrivacyShield = value
                            save(orRestore: { conversation.requiresPrivacyShield = previous })
                        }))
                    }
                    Section {
                        Button("清空聊天记录", role: .destructive) { onClear(); dismiss() }
                    } footer: {
                        Text("清空仅作用于本机，不会撤回其他设备已收到的消息。")
                    }
                }
                if !onlineMode {
                    Section("本地演示") {
                        Toggle("正在输入状态", isOn: Binding(get: { typingStatus == .typing }, set: { typingStatus = $0 ? .typing : .idle }))
                    }
                }
            }
            .navigationTitle("聊天详情")
            .toolbar { Button("完成") { dismiss() } }
            .alert("保存失败", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("确认", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }
    private func save(orRestore restore: () -> Void) {
        do { try context.save() }
        catch { restore(); errorMessage = LumaError.message(for: error) }
    }
}

private struct ChatAttachmentsView: View {
    let user: User
    let conversation: Conversation
    @Environment(\.modelContext) private var context
    @Environment(SecurityManager.self) private var security
    @Environment(\.dismiss) private var dismiss
    @Query private var allMessages: [Message]

    init(user: User, conversation: Conversation) {
        self.user = user
        self.conversation = conversation
        let chatID = conversation.id
        _allMessages = Query(filter: #Predicate { $0.conversationID == chatID && !$0.deletedLocally },
                             sort: \Message.timestamp, order: .reverse)
    }
    @State private var preview: AttachmentPreview?
    @Environment(\.scenePhase) private var scenePhase
    @State private var loading: AttachmentRequest?
    @State private var errorMessage: String?

    private var attachments: [Message] {
        allMessages.filter { $0.conversationID == conversation.id && $0.isContentAvailable && $0.type != .text }
    }

    var body: some View {
        List {
            if attachments.isEmpty {
                ContentUnavailableView {
                    Label("还没有媒体或文件", systemImage: "photo.on.rectangle")
                } description: {
                    Text("此聊天的图片、语音和文件会显示在这里。")
                } actions: {
                    Button("返回聊天") { dismiss() }
                }
            }
            ForEach(attachments) { message in
                Button {
                    guard message.transportEncryptionVersion == 4, loading == nil else { return }
                    let request = AttachmentRequest(messageID: message.id)
                    loading = request
                    Task {
                        defer { if loading == request { loading = nil } }
                        guard loading == request, scenePhase == .active, message.canStayPresented else { return }
                        do {
                            let result = try await ChatViewModel(context: context, security: security)
                                .downloadOnlineAttachment(message, user: user)
                            guard loading == request, scenePhase == .active, security.phase == .unlocked,
                                  security.activeUserID == user.userID, message.canStayPresented else { return }
                            preview = AttachmentPreview(message: message, data: result.0, name: result.1, type: result.2)
                        } catch { if loading == request { errorMessage = LumaError.message(for: error) } }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: message.type == .image ? "photo" : message.type == .voice ? "waveform" : "doc")
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(message.type == .image ? "图片" : message.type == .voice ? "语音" : "文件")
                            Text(message.timestamp, format: .dateTime.year().month().day())
                                .font(.caption).foregroundStyle(.secondary)
                            if message.transportEncryptionVersion != 4 {
                                Text("本地模拟附件不可预览").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if loading?.messageID == message.id { ProgressView() }
                    }
                }
                .disabled(message.transportEncryptionVersion != 4 || loading != nil)
            }
        }
        .navigationTitle("媒体与文件")
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { preview = nil; loading = nil }
        }
        .onDisappear { loading = nil }
        .onChange(of: preview?.message.canStayPresented) { _, available in
            if available == false { preview = nil }
        }
        .protectedSheet(item: $preview) { AttachmentPreviewView(preview: $0) }
        .alert("附件无法打开", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("确认", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }
}

private struct ChatSecurityView: View {
    let user: User
    let friend: Friend
    let conversation: Conversation?
    let onlineMode: Bool
    @Environment(SecurityManager.self) private var security
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?
    @State private var statusRefresh = false

    var body: some View {
        NavigationStack {
            Form {
                Section("当前聊天") {
                    LabeledContent("消息保护", value: onlineMode ? "在线密文传输基础" : "本机加密保存")
                    LabeledContent("聊天锁", value: conversation?.requiresUnlock == true ? "已开启" : "未开启")
                    LabeledContent("敏感聊天保护", value: conversation?.requiresPrivacyShield == true ? "已开启" : "未开启")
                }
                Section("本机模拟会话") {
                    LabeledContent("状态", value: friend.sessionStatus == "identityKeyChanged" ||
                                   friend.sessionStatus == "identityReverified" ? "旧会话已暂停" :
                                   security.localSessionStatus(for: user, friend: friend, context: context))
                        .id(statusRefresh)
                    if friend.sessionStatus != "identityKeyChanged" &&
                        (security.localSessionStatus(for: user, friend: friend, context: context) == "未建立" ||
                         friend.sessionStatus == "identityReverified") {
                        Button("建立本机模拟会话") {
                            do { try security.createLocalSession(for: user, friend: friend, context: context); statusRefresh.toggle() }
                            catch { errorMessage = LumaError.message(for: error) }
                        }
                    }
                }
                Section("好友身份") {
                    LabeledContent("验证状态", value: friend.sessionStatus == "identityKeyChanged" ? "身份已变化 · 需要重新验证" :
                                   friend.identityFingerprint == nil ? "尚未核对" : "身份已记录 · 尚需人工核对")
                }
                Section { Text("核对安全码请前往好友资料。整体保护与技术说明位于设置的隐私与安全页面。") }
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("当前聊天安全")
            .toolbar { Button("完成") { dismiss() } }
            .alert("建立会话失败", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("确认", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }
}

private struct LocalSearchView: View {
    let user: User
    let conversationID: UUID?
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(SecurityManager.self) private var security
    @Query private var friends: [Friend]
    @Query private var conversations: [Conversation]
    @State private var query = ""
    @State private var request: UUID?
    @State private var results: [LocalSearchResult] = []
    @State private var isSearching = false
    @State private var errorMessage: String?

    init(user: User, conversationID: UUID? = nil) {
        self.user = user
        self.conversationID = conversationID
        let ownerID = user.id
        _friends = Query(filter: #Predicate { $0.ownerID == ownerID })
        _conversations = Query(filter: #Predicate { $0.ownerID == ownerID })
    }

    private var allowed: Bool {
        scenePhase == .active && security.phase == .unlocked && security.activeUserID == user.userID &&
            !(security.preferences.privacyModeEnabled && security.preferences.privacyModeLockChats)
    }

    private var rows: [(result: LocalSearchResult, friend: Friend)] {
        guard allowed, !results.isEmpty else { return [] }
        let contacts = Dictionary(uniqueKeysWithValues: friends.map { ($0.id, $0) })
        let chats = Dictionary(uniqueKeysWithValues: conversations.map { ($0.id, $0) })
        let hiddenFriends = Set(conversations.filter {
            $0.requiresUnlock == true || $0.requiresPrivacyShield == true
        }.map(\.friendID))
        return results.compactMap { result in
            if let expiry = result.expiresAt, expiry <= .now { return nil }
            if let id = result.conversationID {
                guard let chat = chats[id], chat.requiresUnlock != true, chat.requiresPrivacyShield != true,
                      let friend = contacts[chat.friendID] else { return nil }
                return (result, friend)
            }
            guard !hiddenFriends.contains(result.sourceID), let friend = contacts[result.sourceID] else { return nil }
            return (result, friend)
        }
    }

    var body: some View {
        let visible = rows
        List {
            if !allowed {
                ContentUnavailableView("搜索已暂停", systemImage: "lock", description: Text("受保护的内容不会出现在搜索结果中。"))
            } else if request == nil {
                ContentUnavailableView("本地搜索", systemImage: "magnifyingglass", description:
                    Text(conversationID == nil ? "输入关键词并按搜索，查找本机消息、文件名和好友备注。" : "输入关键词并按搜索，查找这段聊天的消息与文件。"))
            } else if isSearching {
                ProgressView("正在搜索")
            } else if visible.isEmpty {
                ContentUnavailableView {
                    Label("没有找到结果", systemImage: "magnifyingglass")
                } description: {
                    Text("试试其他关键词。受保护的聊天不会出现在结果中。")
                } actions: {
                    Button("清除搜索") { query = "" }
                }
            } else {
                ForEach(visible, id: \.result.id) { row in
                    NavigationLink {
                        ChatDetailView(user: user, friend: row.friend)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(row.result.preview).lineLimit(2)
                            Text(row.result.kind == "friend" ? "好友备注" : row.result.kind == "file" ? "文件名" : "消息")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if results.count == SearchIndexService.resultLimit {
                    Text("最多显示 \(SearchIndexService.resultLimit) 条结果，请缩小搜索范围。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .searchable(text: $query, prompt: "搜索本机内容")
        .onChange(of: query) { _, _ in reset() }
        .onChange(of: allowed) { _, value in if !value { query = ""; reset() } }
        .onDisappear { query = ""; reset() }
        .onSubmit(of: .search) { submit() }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.willSave, object: context)) { _ in
            guard request != nil else { return }
            // Invalidate plaintext before an edit, purge or privacy change can leave a stale result.
            let changes = context.changedModelsArray + context.deletedModelsArray
            let sources = Set(results.map(\.sourceID))
            let messages = Set(results.compactMap(\.messageID))
            let chats = Set(results.compactMap(\.conversationID))
            if changes.contains(where: { model in
                if let message = model as? Message { return isSearching || messages.contains(message.id) }
                if let chat = model as? Conversation { return isSearching || chats.contains(chat.id) || sources.contains(chat.friendID) }
                if let friend = model as? Friend { return isSearching || sources.contains(friend.id) }
                if let item = model as? Attachment { return isSearching || sources.contains(item.id) }
                return false
            }) || (isSearching && context.insertedModelsArray.contains { $0 is Friend || $0 is Message || $0 is Conversation || $0 is Attachment }) {
                submit()
            }
        }
        .task(id: request) { await performSearch() }
        .task(id: results.compactMap(\.expiresAt).min()) {
            guard let next = results.compactMap(\.expiresAt).min() else { return }
            do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) }
            catch { return }
            results.removeAll { ($0.expiresAt ?? .distantFuture) <= .now }
        }
        .navigationTitle(conversationID == nil ? "本地搜索" : "搜索聊天")
        .alert("搜索失败", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("确认", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func reset() {
        request = nil
        isSearching = false
        results = []
    }

    private func submit() {
        reset()
        guard allowed, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        request = UUID()
        isSearching = true
    }

    private func performSearch() async {
        guard let token = request, allowed else { return }
        do {
            let found = try await ChatViewModel(context: context, security: security)
                .search(query, for: user, conversationID: conversationID)
            guard request == token, allowed, !Task.isCancelled else { return }
            results = found
            isSearching = false
        } catch {
            guard request == token, allowed, !Task.isCancelled else { return }
            reset()
            errorMessage = LumaError.message(for: error)
        }
    }
}

private struct FavoriteMessagesView: View {
    let user: User
    @Environment(\.modelContext) private var context
    @Environment(SecurityManager.self) private var security
    @Environment(\.dismiss) private var dismiss
    @Query private var friends: [Friend]
    @Query private var conversations: [Conversation]
    @Query(filter: #Predicate<Message> { $0.isFavorite == true && !$0.deletedLocally },
           sort: \Message.timestamp, order: .reverse) private var messages: [Message]
    private var favorites: [Message] {
        let lockAll = security.preferences.privacyModeEnabled && security.preferences.privacyModeLockChats
        let ids = Set(conversations.filter {
            $0.ownerID == user.id && $0.requiresPrivacyShield != true && $0.requiresUnlock != true && !lockAll
        }.map(\.id))
        return messages.filter { ids.contains($0.conversationID) && $0.isFavorite == true && $0.isContentAvailable }
    }
    var body: some View {
        List {
            let visible = favorites
            if visible.isEmpty {
                ContentUnavailableView {
                    Label("还没有收藏消息", systemImage: "star")
                } description: {
                    Text("长按消息即可收藏。受保护聊天的收藏不会在此显示。")
                } actions: {
                    Button("返回聊天") { dismiss() }
                }
            }
            ForEach(visible) { message in
                if let conversation = conversations.first(where: { $0.id == message.conversationID }),
                   let friend = friends.first(where: { $0.id == conversation.friendID }) {
                    NavigationLink {
                        ChatDetailView(user: user, friend: friend)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(security.friendDisplayName(friend, context: context)).font(.caption).foregroundStyle(.secondary)
                            Text(ChatViewModel(context: context, security: security).visibleContent(for: message))
                                .lineLimit(2)
                        }
                    }
                }
            }
        }.navigationTitle("收藏消息")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
    }
}

#Preview("聊天 · 深色与大字体") {
    let container = try! ModelContainer(for: User.self, Device.self, Friend.self, Conversation.self, Message.self, MessageTombstone.self, Attachment.self, UserPresence.self, Reaction.self, SearchIndexEntry.self, V4PendingEvent.self, SessionKey.self, PreKeyMetadata.self, ChainState.self, V4SessionMetadata.self, V4DeviceMetadata.self, OutgoingMessageQueueItem.self, CleanupState.self,
                                        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    let user = User(userID: "alice", nickname: "Alice", passwordHash: "preview")
    let friend = Friend(ownerID: user.id, userID: "bob", nickname: "Bob")
    let conversation = Conversation(ownerID: user.id, friendID: friend.id)
    container.mainContext.insert(user)
    container.mainContext.insert(friend)
    container.mainContext.insert(conversation)
    return NavigationStack { ChatDetailView(user: user, friend: friend) }
        .modelContainer(container)
        .environment(SecurityManager())
        .environment(PrivacyShieldManager())
        .environment(RemoteSyncScheduler())
        .preferredColorScheme(.dark)
        .environment(\.dynamicTypeSize, .accessibility1)
}
