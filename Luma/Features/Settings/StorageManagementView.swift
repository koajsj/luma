import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum StorageManagementMode {
    case overview, backup, cache
}

struct StorageManagementView: View {
    let user: User
    var mode: StorageManagementMode = .overview
    @Environment(SecurityManager.self) private var security
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Query private var cleanupStates: [CleanupState]
    @State private var backupPassword = ""
    @State private var backupURL: URL?
    @State private var preview: BackupManager.Preview?
    @State private var showingImporter = false
    @State private var confirmingCacheClear = false
    @State private var operation: Operation?
    @State private var notice: String?
    @State private var noticeIsError = false
    @State private var usage: (messages: Int, avatars: Int64, backups: Int64)?

    private enum Operation: Equatable {
        case create, verify(URL), restore(Data)

        var progress: String {
            switch self {
            case .create: "正在加密本机数据…"
            case .verify: "正在验证密码和备份内容…"
            case .restore: "正在恢复并检查本机数据…"
            }
        }
    }

    private var busy: Bool { operation != nil }

    private func loadUsage() {
        guard mode != .backup else { return }
        do {
            let owner = user.id
            let friends = try context.fetch(FetchDescriptor<Friend>(predicate: #Predicate { $0.ownerID == owner }))
            let chats = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.ownerID == owner }))
            let ids = chats.map(\.id)
            let count = try context.fetchCount(FetchDescriptor<Message>(predicate: #Predicate { ids.contains($0.conversationID) }))
            let avatars = try friends.reduce(Int64(try security.userProfile(user, context: context).avatar?.count ?? 0)) {
                $0 + Int64(try security.friendProfile($1, context: context).avatar?.count ?? 0)
            }
            let backups = try BackupManager.temporaryExports(for: user.userID).reduce(Int64(0)) {
                $0 + Int64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            usage = (count, avatars, backups)
        } catch { usage = nil; noticeIsError = true; notice = LumaError.message(for: error) }
    }

    var body: some View {
        Form {
            if mode != .backup {
                Section("本机用量") {
                    if let usage {
                        LabeledContent("消息记录", value: "\(usage.messages) 条")
                        LabeledContent("头像图片", value: ByteCountFormatter.string(fromByteCount: usage.avatars, countStyle: .file))
                        LabeledContent("临时备份", value: ByteCountFormatter.string(fromByteCount: usage.backups, countStyle: .file))
                    } else {
                        Button("重新读取本机用量") { loadUsage() }
                    }
                }
            }
            if mode == .overview {
                Section("管理") {
                    NavigationLink { StorageManagementView(user: user, mode: .backup) } label: {
                        Label("备份与恢复", systemImage: "arrow.clockwise.icloud")
                    }
                    NavigationLink { StorageManagementView(user: user, mode: .cache) } label: {
                        Label("缓存管理", systemImage: "trash")
                    }
                }
            }
            if mode == .backup {
                Section {
                    Label("备份你的 Luma 数据", systemImage: "externaldrive.badge.timemachine")
                    Text("密码丢失将无法解密。备份不含附件原件、设备密钥或在线消息。")
                        .foregroundStyle(.secondary)
                }
                Section("加密备份") {
                    SecureField("备份密码（至少 8 位）", text: $backupPassword)
                        .disabled(busy)
                    if backupURL == nil {
                        ContentUnavailableView {
                            Label("本次还没有生成备份", systemImage: "externaldrive.badge.plus")
                        } description: {
                            Text("输入备份密码后创建加密备份。")
                        } actions: {
                            Button("创建备份") { operation = .create }
                                .disabled(backupPassword.count < 8 || busy)
                        }
                    } else if let backupURL {
                        Button("重新创建备份") { operation = .create }
                            .disabled(backupPassword.count < 8 || busy)
                        ShareLink(item: backupURL) { Label("导出 Luma 备份", systemImage: "square.and.arrow.up") }
                    }
                    Button("选择备份并预览") { showingImporter = true }
                        .disabled(backupPassword.isEmpty || busy)
                    NavigationLink("备份说明") { BackupDetailsView() }
                    if cleanupStates.contains(where: { $0.ownerID == user.id && $0.operation == "backupRestore" && $0.dataCommitted && $0.state != "completed" }) {
                        Button("继续完成恢复清理") {
                            do {
                                try BackupManager.resumeRestoreCleanup(for: user, context: context,
                                    encryption: security.encryptionService(),
                                    keychain: security.sessionManager(context: context).keychain)
                                try security.reloadPreferences(for: user, context: context)
                                noticeIsError = false; notice = "恢复清理已完成"
                            } catch { noticeIsError = true; notice = LumaError.message(for: error) }
                        }
                    }
                }
            }
            if mode == .cache {
                Section("缓存") {
                    Button("清理缓存", role: .destructive) { confirmingCacheClear = true }
                    Text("仅清理当前账号的临时加密备份。已导出的文件及聊天记录不受影响。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .disabled(busy)
        .safeAreaInset(edge: .bottom) {
            if let operation {
                ProgressView(operation.progress)
                    .padding().frame(maxWidth: .infinity).background(.regularMaterial)
            }
        }
        .navigationTitle(mode == .overview ? "数据管理" : mode == .backup ? "备份与恢复" : "缓存管理")
        .onAppear { loadUsage() }
        .onDisappear { clearSensitiveState() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { clearSensitiveState() }
        }
        .task(id: operation) {
            guard let operation else { return }
            await perform(operation)
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.data]) { result in
            do { operation = .verify(try result.get()) }
            catch { noticeIsError = true; notice = "无法读取所选文件，请检查文件权限。" }
        }
        .alert("替换当前账号本机数据？", isPresented: Binding(
            get: { preview != nil && operation == nil },
            set: { if !$0 { preview = nil } }
        ), presenting: preview) { info in
            Button("替换并恢复", role: .destructive) { operation = .restore(info.encryptedFile) }
            Button("取消", role: .cancel) { preview = nil }
        } message: { info in
            Text("已验证 @\(user.userID) 的备份，包含 \(info.friends) 位好友、\(info.conversations) 个聊天、\(info.messages) 条未过期消息。恢复会替换当前本机数据和偏好设置，不能撤销。请先导出需要保留的数据。")
        }
        .confirmationDialog("清理临时备份文件？", isPresented: $confirmingCacheClear) {
            Button("清理缓存", role: .destructive) { clearCache() }
            Button("取消", role: .cancel) { }
        } message: { Text("将删除本机临时生成的加密备份。如果还未导出，请先保存备份文件。聊天记录和密钥不会受影响。") }
        .alert(noticeIsError ? "操作失败" : "操作完成", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("确认", role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
    }

    private func clearSensitiveState() {
        operation = nil
        preview = nil
        backupPassword = ""
    }

    private func perform(_ action: Operation) async {
        defer { if !Task.isCancelled { operation = nil } }
        do {
            try Task.checkCancellation()
            guard try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
            let generation = security.authorizationGeneration
            let manager = BackupManager(context: context, encryption: try security.encryptionService(),
                                        sessions: try security.sessionManager(context: context))
            switch action {
            case .create:
                let url = try await manager.exportFile(user: user, password: backupPassword, security: security)
                try Task.checkCancellation()
                backupURL = url
                notice = "加密备份已生成。请导出文件并妥善保管备份密码。"
            case .verify(let url):
                let info = try await BackupManager.preview(url: url, password: backupPassword, userID: user.userID)
                try Task.checkCancellation()
                guard generation == security.authorizationGeneration, try security.currentUserID() == user.userID else { throw MessageStoreError.locked }
                preview = info
                return
            case .restore(let file):
                do {
                    try await manager.restore(file, password: backupPassword, into: user, security: security)
                } catch BackupError.cleanupRequired {
                    // Data is already committed. Do not keep using the previous privacy settings.
                    security.lock()
                    throw BackupError.cleanupRequired
                }
                do { try security.reloadPreferences(for: user, context: context) }
                catch { security.lock(); throw error }
                notice = "恢复完成。请重新同步在线好友，并核对尚未验证的身份。"
            }
            backupPassword = ""
            noticeIsError = false
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            guard !Task.isCancelled else { return }
            noticeIsError = true
            notice = LumaError.message(for: error)
        }
    }

    private func clearCache() {
        do {
            try BackupManager.deleteTemporaryExports(for: user.userID)
            loadUsage()
            backupURL = nil
            noticeIsError = false
            notice = "缓存已清理"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch { noticeIsError = true; notice = LumaError.message(for: error) }
    }
}

private struct BackupDetailsView: View {
    var body: some View {
        Form {
            Section("保护方式") {
                Text("备份使用独立密码加密，不含账号密码验证值、PIN、登录状态或 Keychain 私钥。")
            }
            Section("恢复范围") {
                Text("只恢复当前 UserID 的本机资料、好友、聊天和附件描述。包含在线历史、未发送队列或同步进度时无法安全替换。Face ID、设备绑定和已核对的身份以本机为准。")
            }
        }
        .navigationTitle("备份说明")
    }
}
