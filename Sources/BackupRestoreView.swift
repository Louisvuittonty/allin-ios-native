import SwiftUI
import UniformTypeIdentifiers

struct BackupRestoreView: View {
    @ObservedObject var store: GatewayStore
    @State private var exportPassword = ""
    @State private var exportConfirmation = ""
    @State private var importPassword = ""
    @State private var preparedURL: URL?
    @State private var pendingRestore: EncryptedBackupPayload?
    @State private var choosingFile = false
    @State private var confirmingRestore = false
    @State private var alertMessage: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section("导出加密备份") {
                Text("备份包含网关密钥、全部设置和已保存的供应商凭据。使用 PBKDF2-HMAC-SHA256（600,000 次）派生密钥，并以 AES-256-GCM 加密；原始凭据不会落盘。恢复后网关保持停止。")
                    .font(.footnote).foregroundStyle(.secondary)
                SecureField("备份口令（至少 12 个字符）", text: $exportPassword)
                    .textContentType(.newPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("再次输入备份口令", text: $exportConfirmation)
                    .textContentType(.newPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    Task { await prepareExport() }
                } label: {
                    Label(busy ? "正在加密…" : "生成备份", systemImage: "lock.doc")
                }
                .disabled(busy || exportPassword.count < 12 || exportPassword.count > 1024 || exportPassword != exportConfirmation)
                if let preparedURL {
                    ShareLink(item: preparedURL) {
                        Label("分享或存储加密备份", systemImage: "square.and.arrow.up")
                    }
                }
            }
            Section("恢复加密备份") {
                SecureField("备份口令", text: $importPassword)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    choosingFile = true
                } label: {
                    Label(busy ? "正在读取…" : "选择备份文件", systemImage: "folder")
                }
                .disabled(busy || importPassword.count < 12 || importPassword.count > 1024)
                Text("恢复会替换当前设置、路由、用量和钥匙串凭据，并切换到备份中的网关密钥，使现有客户端通常需要重新配置；若备份来自同一密钥快照，原授权密钥可能继续有效。只有确认后才提交；网关恢复为停止状态。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("加密备份")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { await inspectBackup(url) }
            case .failure(let error): alertMessage = error.localizedDescription
            }
        }
        .confirmationDialog("覆盖当前配置并导入？", isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("替换设置与凭据", role: .destructive) { performRestore() }
            Button("取消", role: .cancel) { pendingRestore = nil }
        } message: {
            Text("此操作替换所有供应商、账户密钥、路由、隐私规则、用量和网关密钥。恢复完成后网关保持停止，必须手动启动。")
        }
        .alert("加密备份", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) { alertMessage = nil }
        } message: { Text(alertMessage ?? "") }
        .disabled(busy)
    }

    @MainActor
    private func prepareExport() async {
        busy = true; defer { busy = false }
        do {
            let payload = try store.makeBackupPayload()
            let password = exportPassword
            let data = try await Task.detached(priority: .userInitiated) {
                try EncryptedBackup.seal(payload, passphrase: password)
            }.value
            let filename = "AllIn-Encrypted-Backup-\(UUID().uuidString).json"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            preparedURL = url
            exportPassword = ""; exportConfirmation = ""
            alertMessage = "已生成加密备份。口令不会随备份保存；丢失口令后无法恢复。"
        } catch { alertMessage = error.localizedDescription }
    }

    @MainActor
    private func inspectBackup(_ url: URL) async {
        busy = true; defer { busy = false }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try await Task.detached(priority: .userInitiated) {
                try readBackupFileBounded(url)
            }.value
            let password = importPassword
            let payload = try await Task.detached(priority: .userInitiated) {
                try EncryptedBackup.open(data, passphrase: password)
            }.value
            pendingRestore = payload
            importPassword = ""
            confirmingRestore = true
        } catch { alertMessage = error.localizedDescription }
    }

    private func performRestore() {
        guard let payload = pendingRestore else { return }
        do {
            try store.restoreBackupPayload(payload)
            pendingRestore = nil; preparedURL = nil
            exportPassword = ""; exportConfirmation = ""; importPassword = ""
            alertMessage = "备份恢复成功。网关保持停止，请检查设置后手动启动。"
        } catch {
            pendingRestore = nil
            alertMessage = "恢复失败：\(error.localizedDescription)。为安全起见，网关保持停止；若提示钥匙串回滚不确定，请勿启动并检查账户凭据。"
        }
    }
}

private func readBackupFileBounded(_ url: URL) throws -> Data {
    let limit = 64 * 1024 * 1024
    if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
       let size = attributes[.size] as? NSNumber, size.intValue > limit {
        throw BackupError.tooLarge
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var data = Data()
    data.reserveCapacity(128 * 1024)
    while true {
        let remaining = limit + 1 - data.count
        guard remaining > 0 else { throw BackupError.tooLarge }
        let chunk = try handle.read(upToCount: min(64 * 1024, remaining)) ?? Data()
        if chunk.isEmpty { break }
        data.append(chunk)
        guard data.count <= limit else { throw BackupError.tooLarge }
    }
    return data
}
