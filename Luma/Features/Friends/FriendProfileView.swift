import SwiftData
import SwiftUI

struct FriendProfileView: View {
    @Bindable var friend: Friend
    @Environment(\.modelContext) private var context
    @Environment(SecurityManager.self) private var security
    @Environment(\.dismiss) private var dismiss
    @Query private var presences: [UserPresence]
    @Query private var users: [User]
    @State private var remark = ""
    @State private var editingRemark = false
    @State private var confirmingDelete = false
    @State private var removing = false
    @State private var errorMessage: String?

    private var presence: UserPresence? { presences.first { $0.friendID == friend.id } }

    var body: some View {
        let profile = try? security.friendProfile(friend, context: context)
        Form {
            Section {
                ProfileHeaderView(name: profile?.displayName ?? "资料不可读取",
                                  subtitle: "@\(friend.userID)", imageData: profile?.avatar)
            }
            Section("资料") {
                LabeledContent("昵称", value: profile?.nickname ?? "资料不可读取")
                LabeledContent("UserID", value: friend.userID)
                LabeledContent("备注", value: profile?.remark.isEmpty == false ? profile?.remark ?? "" : "未设置")
                Button {
                    do { remark = try security.privateStore(context: context).remark(for: friend); editingRemark = true }
                    catch { errorMessage = LumaError.message(for: error) }
                } label: { Label("修改备注", systemImage: "pencil") }
            }
            Section("隐私设置") {
                Toggle("在好友列表中隐藏资料", isOn: Binding(get: { profile?.privacyRestricted ?? false }, set: {
                    do { try security.privateStore(context: context).savePrivacyRestricted($0, for: friend) }
                    catch { errorMessage = LumaError.message(for: error) }
                }))
                Text("只在本机好友列表中显示 UserID，隐藏昵称、头像和备注。其他页面不受影响。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if friend.remoteUserID != nil,
               let owner = users.first(where: { $0.id == friend.ownerID }) {
                Section("身份") {
                    NavigationLink {
                        IdentityVerificationView(user: owner, friend: friend)
                    } label: {
                        if friend.sessionStatus == "identityKeyChanged" {
                            Label("身份已变化，重新核对", systemImage: "exclamationmark.shield").foregroundStyle(.orange)
                        } else {
                            Label("安全验证", systemImage: "checkmark.shield")
                        }
                    }
                }
            }
            if friend.remoteUserID == nil {
                Section("在线状态 · 本地演示") {
                    LabeledContent("状态", value: security.preferences.effectiveOnlineStatus ?
                                   (presence?.onlineStatus == .online ? "在线（本地模拟）" :
                                    presence?.onlineStatus == .offline ? "离线（本地模拟）" : "未知") : "已隐藏")
                    if security.preferences.effectiveLastSeen, let date = presence?.lastSeenAt {
                        LabeledContent("最后在线") { Text(date, style: .relative) }
                    }
                    Button(presence?.onlineStatus == .online ? "模拟离线" : "模拟在线") {
                        do { try FriendsViewModel(context: context).setMockOnline(presence?.onlineStatus != .online, for: friend) }
                        catch { errorMessage = LumaError.message(for: error) }
                    }
                }
            }
            Section { Button("移除好友", role: .destructive) { confirmingDelete = true } }
        }
        .disabled(removing)
        .overlay { if removing { ProgressView("正在移除好友") } }
        .navigationTitle("好友资料")
        .alert("修改备注", isPresented: $editingRemark) {
            TextField("备注", text: $remark)
            Button("保存") {
                do { try security.privateStore(context: context).saveRemark(remark, for: friend) }
                catch { errorMessage = LumaError.message(for: error) }
            }
            Button("取消", role: .cancel) { }
        } message: { Text("备注仅自己可见。") }
        .confirmationDialog("移除这位好友？", isPresented: $confirmingDelete) {
            Button("移除好友", role: .destructive) { deleteFriend() }
            Button("取消", role: .cancel) { }
        } message: { Text(friend.remoteUserID == nil ? "将删除本机聊天记录与会话，无法撤销。" : "将移除在线好友关系，同时删除本机聊天记录与会话，无法撤销。") }
        .alert("操作失败", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("确认", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func deleteFriend() {
        guard !removing else { return }
        removing = true
        Task {
            defer { removing = false }
            do {
                try await FriendsViewModel(context: context).removeRemoteFriendIfNeeded(friend, security: security)
                try deleteLocalFriend()
            } catch { errorMessage = LumaError.message(for: error) }
        }
    }

    private func deleteLocalFriend() throws {
        let owner = friend.ownerID
        do {
            let friendID = friend.id
            let conversations = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate {
                $0.friendID == friendID && $0.ownerID == owner
            }))
            let conversationIDs = conversations.map(\.id)
            let allMessages = try context.fetch(FetchDescriptor<Message>(predicate: #Predicate {
                conversationIDs.contains($0.conversationID)
            }))
            let v4Vault = V4SessionVault()
            let ownerUserID = try security.currentUserID()
            let sessionsToRemove = try context.fetch(FetchDescriptor<V4SessionMetadata>(predicate: #Predicate {
                $0.ownerID == owner && $0.friendID == friendID
            })).filter { metadata in
                // A legacy own-device row may reference the first chat it served.
                // Only delete chains whose Keychain owner is this contact.
                if let session = try v4Vault.loadSession(userID: ownerUserID, local: metadata.localDeviceID,
                                                         remote: metadata.remoteDeviceID),
                   session.remoteUserID != friend.remoteUserID {
                    guard session.remoteUserID == (try RemoteSessionStore().registration(for: ownerUserID))?.backendUserID
                    else { throw V4ProtocolError.untrustedIdentity }
                    metadata.friendID = nil
                    return false
                }
                return true
            }
            let attachments = try context.fetch(FetchDescriptor<Attachment>())
            let reactions = try context.fetch(FetchDescriptor<Reaction>())
            let indexes = try context.fetch(FetchDescriptor<SearchIndexEntry>(predicate: #Predicate { $0.ownerID == owner }))
            let sessionKeys = try context.fetch(FetchDescriptor<SessionKey>(predicate: #Predicate { $0.friendID == friendID }))
            let messageIDs = Set(allMessages.map(\.id))
            let store = MessageStore(context: context, encryption: try security.encryptionService())
            for message in allMessages where message.transportEncryptionVersion == 4 {
                message.deleted = true
                // Validate all evidence before touching files. The rows themselves are removed below.
                try store.retainV4Tombstone(for: message, eraseContent: false)
            }
            for item in try context.fetch(FetchDescriptor<OutgoingMessageQueueItem>()).filter({
                $0.ownerID == friend.ownerID && messageIDs.contains($0.messageID)
            }) { context.delete(item) }
            for item in try context.fetch(FetchDescriptor<V4PendingEvent>()).filter({
                $0.ownerID == friend.ownerID && messageIDs.contains($0.messageID)
            }) { context.delete(item) }
            var sourceIDs = messageIDs
            sourceIDs.insert(friendID)
            for attachment in attachments where messageIDs.contains(attachment.messageID) {
                sourceIDs.insert(attachment.id)
                context.delete(attachment)
            }
            for reaction in reactions where messageIDs.contains(reaction.messageID) { context.delete(reaction) }
            for index in indexes where sourceIDs.contains(index.sourceID) { context.delete(index) }
            for message in allMessages { context.delete(message) }
            for conversation in conversations { context.delete(conversation) }
            let sessions = try security.sessionManager(context: context)
            for key in sessionKeys where key.ownerID == nil || key.ownerID == owner {
                try sessions.deleteKeyMaterial(for: key)
                context.delete(key)
            }
            if let remoteUserID = friend.remoteUserID,
               let registration = try RemoteSessionStore().registration(for: ownerUserID) {
                try v4Vault.discardPendingForRemoteUser(userID: ownerUserID,
                    localDeviceID: registration.backendDeviceID, remoteUserID: remoteUserID)
            }
            for session in sessionsToRemove {
                try v4Vault.deletePeer(userID: ownerUserID,
                    localDeviceID: session.localDeviceID, remoteDeviceID: session.remoteDeviceID)
                context.delete(session)
            }
            for presence in presences where presence.friendID == friend.id { context.delete(presence) }
            if let remoteUserID = friend.remoteUserID {
                for trust in try context.fetch(FetchDescriptor<RemoteDeviceTrust>()).filter({
                    $0.ownerID == friend.ownerID && $0.peerUserID == remoteUserID
                }) { context.delete(trust) }
            }
            context.delete(friend)
            try context.save()
        } catch { context.rollback(); throw error }
        try FileTransferService(ownerID: owner, encryption: security.encryptionService()).removeOrphans(in: context)
        dismiss()
    }
}
