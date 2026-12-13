import SwiftData
import SwiftUI

struct FriendsView: View {
    let user: User
    @Environment(SecurityManager.self) private var security
    @Environment(\.modelContext) private var context
    @Query private var allFriends: [Friend]
    @Query private var presences: [UserPresence]
    @Query private var conversations: [Conversation]
    @State private var showingAdd = false
    @State private var selectedFriend: Friend?
    @State private var searchText = ""

    init(user: User) {
        self.user = user
        let owner = user.id
        _allFriends = Query(filter: #Predicate<Friend> { $0.ownerID == owner })
        _conversations = Query(filter: #Predicate<Conversation> { $0.ownerID == owner })
    }

    private struct Row: Identifiable {
        var friend: Friend
        var name: String
        var avatar: Data?
        var changed: Bool
        var online: Bool
        var id: UUID { friend.id }
    }

    private var rows: [Row] {
        let preferences = security.preferences
        let protected = Set(conversations.filter {
            $0.requiresUnlock == true || $0.requiresPrivacyShield == true ||
                (preferences.privacyModeEnabled && preferences.privacyModeLockChats)
        }.map(\.friendID))
        let online = Set(presences.filter { $0.onlineStatus == .online }.map(\.friendID))
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Decrypt once per contact per pass, never from a sort comparator.
        return allFriends.compactMap { friend -> Row? in
            let profile = try? security.friendProfile(friend, context: context)
            let restricted = profile?.privacyRestricted == true
            let name = restricted ? "@\(friend.userID)" : profile?.displayName ?? "资料不可读取"
            guard query.isEmpty || name.localizedStandardContains(query) ||
                    friend.userID.localizedStandardContains(query) else { return nil }
            return Row(friend: friend, name: name, avatar: restricted ? nil : profile?.avatar,
                       changed: friend.sessionStatus == "identityKeyChanged",
                       online: friend.remoteUserID == nil && !restricted && !protected.contains(friend.id) &&
                           preferences.effectiveOnlineStatus && online.contains(friend.id))
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.friend.userID < $1.friend.userID : order == .orderedAscending
        }
    }

    var body: some View {
        let visible = rows
        NavigationStack {
            List {
                if allFriends.isEmpty {
                    ContentUnavailableView {
                        Label("还没有好友", systemImage: "person.2")
                    } description: {
                        Text("添加好友，开始一段新的聊天。")
                    } actions: {
                        Button("添加好友") { showingAdd = true }
                            .buttonStyle(.borderedProminent)
                    }
                } else if visible.isEmpty {
                    ContentUnavailableView {
                        Label("没有找到好友", systemImage: "magnifyingglass")
                    } description: {
                        Text("试试其他昵称或 UserID。")
                    } actions: {
                        Button("清除搜索") { searchText = "" }
                    }
                } else {
                    ForEach(visible) { row in
                        NavigationLink {
                            ChatDetailView(user: user, friend: row.friend)
                        } label: {
                            HStack(spacing: 12) {
                                AvatarView(name: row.name, imageData: row.avatar).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(row.name).font(.headline).lineLimit(2)
                                    if row.name != "@\(row.friend.userID)" {
                                        Text("@\(row.friend.userID)").font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    if row.changed {
                                        Label("身份已变化，请重新核对", systemImage: "exclamationmark.shield")
                                            .font(.footnote).foregroundStyle(.orange)
                                    } else if row.online {
                                        Text("在线 · 本地模拟").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.vertical, 3)
                            .accessibilityElement(children: .combine)
                        }
                        .swipeActions { Button { selectedFriend = row.friend } label: { Label("资料", systemImage: "person.crop.circle") } }
                        .accessibilityAction(named: "查看好友资料") { selectedFriend = row.friend }
                    }
                }
            }
            .navigationTitle("好友")
            .searchable(text: $searchText, prompt: "搜索好友")
            .toolbar { Button { showingAdd = true } label: { Label("添加好友", systemImage: "person.badge.plus") } }
            .protectedSheet(isPresented: $showingAdd) { AddFriendView(user: user) }
            .protectedSheet(item: $selectedFriend) { friend in
                NavigationStack {
                    FriendProfileView(friend: friend)
                        .toolbar { Button("完成") { selectedFriend = nil } }
                }
            }
        }
    }
}

struct AddFriendView: View {
    let user: User
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(SecurityManager.self) private var security
    @Query private var users: [User]
    @State private var searchID = ""
    @State private var nickname = ""
    @State private var errorMessage: String?

    private var viewModel: FriendsViewModel { FriendsViewModel(context: context) }

    private var foundUser: User? {
        viewModel.searchableUser(for: searchID, among: users, excluding: user)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("通过 UserID 搜索") {
                    TextField("UserID", text: $searchID)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if let foundUser {
                        let name = (try? security.userProfile(foundUser, context: context).nickname) ?? foundUser.userID
                        HStack(spacing: 12) {
                            AvatarView(name: name, imageData: try? security.userProfile(foundUser, context: context).avatar)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(name).font(.headline)
                                Text("@\(foundUser.userID)").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        Button("添加好友") { add(id: foundUser.userID, name: name) }
                    } else if !searchID.isEmpty {
                        Label("未找到可搜索的本机账号", systemImage: "magnifyingglass")
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    TextField("显示昵称", text: $nickname)
                    Button("添加本地联系人") { add(id: searchID, name: nickname) }
                        .disabled(searchID.isEmpty)
                } header: {
                    Text("本地聊天联系人")
                } footer: {
                    Text("本地联系人仅用于本机聊天交互。UserID 未经服务器验证，也不会向对方发送好友请求。")
                }
                Section("分享") {
                    ShareLink(item: "Luma UserID @\(user.userID)") {
                        Label("分享我的 UserID", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .navigationTitle("添加好友")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
            .alert("无法添加", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("确认", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }

    private func add(id: String, name: String) {
        do {
            try viewModel.addLocalContact(owner: user, userID: id, nickname: name, security: security)
            dismiss()
        } catch { errorMessage = LumaError.message(for: error) }
    }
}

struct AvatarView: View {
    let name: String
    var imageData: Data? = nil
    var size: CGFloat = 44
    var body: some View {
        Group {
            if let imageData, let image = UIImage(data: imageData) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.4, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Color.accentColor)
            }
        }
        .frame(width: size, height: size).clipShape(Circle()).accessibilityLabel(name)
    }
}

struct ProfileHeaderView: View {
    let name: String
    let subtitle: String
    let imageData: Data?

    var body: some View {
        VStack(spacing: 8) {
            AvatarView(name: name, imageData: imageData, size: 80)
            Text(name).font(.title2.weight(.semibold)).lineLimit(2)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }
}
