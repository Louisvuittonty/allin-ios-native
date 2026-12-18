import SwiftUI
import UniformTypeIdentifiers

struct AccountTransferView: View {
    @ObservedObject var store: GatewayStore
    let providerID: String
    let providerName: String
    @State private var imported: [TransferredAPIKey] = []
    @State private var selected = Set<UUID>()
    @State private var duplicateIDs = Set<UUID>()
    @State private var exportURL: URL?
    @State private var message: String?
    @State private var showImportPicker = false
    @State private var confirmImport = false
    @State private var confirmPlainExport = false
    @State private var busy = false

    init(store: GatewayStore, provider: Provider) {
        self.store = store
        providerID = provider.id
        providerName = provider.name
    }

    private var provider: Provider? { store.state.providers.first(where: { $0.id == providerID }) }
    private var externalID: String? { provider.flatMap { $0.serviceKind == nil ? APIKeyAccountTransfer.providerID(for: $0.name) : nil } }
    private var exportRestrictionReason: String? {
        guard let provider, provider.accounts.contains(where: { $0.allowedModels != nil || $0.requestLimitPerMinute != nil || $0.maxConcurrentRequests != nil }) else { return nil }
        return "含账户级模型、速率或并发限制的密钥不能通过 Android 兼容 JSON 导出，以免设置被静默丢弃。请使用加密完整备份。"
    }
    private var importRestrictionReason: String? {
        guard let provider, provider.accounts.contains(where: { $0.allowedModels != nil || $0.requestLimitPerMinute != nil || $0.maxConcurrentRequests != nil }) else { return nil }
        return "当前供应商已有账户级模型、速率或并发限制；普通 API Key 导入无法明确继承这些权限。请在账户设置中创建密钥并配置策略。"
    }
    private var canExport: Bool {
        !busy && externalID != nil && provider?.accounts.isEmpty == false && exportRestrictionReason == nil
    }
    private var importableIDs: Set<UUID> { selected.subtracting(duplicateIDs) }
    private var previewSummary: String {
        let total = imported.count
        let duplicates = duplicateIDs.count
        let added = max(0, total - duplicates)
        return "预览：\(total) 条 · 新增 \(added) 条 · 重复跳过 \(duplicates) 条"
    }

    var body: some View {
        Form {
            Section("匯出 Android 兼容账号") {
                Text("仅支持 All In 标准 API Key 账户；浏览器 OAuth、设备会话、刷新令牌和专属供应商凭据不会导出。")
                    .font(.footnote).foregroundStyle(.secondary)
                Label("导出的 JSON 含未加密明文 API Key；请仅存储或分享至可信位置。建议优先使用口令加密的完整备份。", systemImage: "exclamationmark.shield.fill")
                    .font(.footnote).foregroundStyle(.orange)
                Button("导出 \(providerName) API Key…") { confirmPlainExport = true }
                    .disabled(!canExport)
                if let exportRestrictionReason {
                    Text(exportRestrictionReason).font(.footnote).foregroundStyle(.orange)
                }
                if let exportURL {
                    ShareLink(item: exportURL) { Label("分享或存储 JSON 文件", systemImage: "square.and.arrow.up") }
                }
                if externalID == nil {
                    Text("当前供应商名称无法安全映射到 Android 支持的 API Key 服务商 ID。请勿强行导出为其他供应商。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section("选择性导入") {
                Text("支持 Android All In v1，以及常见旧版 providers/accounts、插件登录和 OpenCode/Magpie API Key JSON；每文件最多 4 MiB / 1,024 条。仅解析可明确识别的 API Key；不会导入 OAuth、Cookie、设备会话或刷新凭据。重复密钥会跳过，不覆盖现有账户。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let importRestrictionReason {
                    Text(importRestrictionReason).font(.footnote).foregroundStyle(.orange)
                }
                Button { showImportPicker = true } label: {
                    Label(busy ? "正在读取…" : "选择账号 JSON 文件", systemImage: "folder")
                }.disabled(busy || externalID == nil || importRestrictionReason != nil)
                if !imported.isEmpty {
                    Text(previewSummary)
                        .font(.subheadline.weight(.medium))
                    ForEach(imported) { entry in
                        AccountTransferRow(entry: entry,
                            isDuplicate: duplicateIDs.contains(entry.id),
                            selected: selectionBinding(for: entry.id))
                    }
                    Button("预览后导入所选 \(importableIDs.count) 条…") { confirmImport = true }
                        .disabled(busy || importableIDs.isEmpty)
                    Button("清除预览", role: .destructive) { imported = []; selected.removeAll(); duplicateIDs.removeAll() }
                        .font(.footnote)
                }
            }
            if let message { Section { Text(message).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) } }
        }
        .navigationTitle("账户 JSON 迁移")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImportPicker, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { await load(url) }
            case .failure(let error): message = "读取失败：\(error.localizedDescription)"
            }
        }
        .confirmationDialog("导出未加密明文 API Key？", isPresented: $confirmPlainExport, titleVisibility: .visible) {
            Button("生成明文账号 JSON", role: .destructive) { Task { await makeExport() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("文件任何人取得后都能使用其中的 API Key，可能产生费用。此文件没有加密。")
        }
        .confirmationDialog("导入所选 API Key？", isPresented: $confirmImport, titleVisibility: .visible) {
            Button("写入钥匙串并添加账户") { commitImport() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将为当前供应商添加 \(importableIDs.count) 条去重后的 API Key。密钥仅写入 iOS 钥匙串；不会覆盖既有账户。")
        }
    }

    private func selectionBinding(for id: UUID) -> Binding<Bool> {
        Binding<Bool>(get: { selected.contains(id) }, set: { isOn in
            if isOn { selected.insert(id) } else { selected.remove(id) }
        })
    }
    @MainActor private func load(_ url: URL) async {
        guard importRestrictionReason == nil else { message = importRestrictionReason; return }
        guard let expected = externalID else { message = "当前供应商不支持导入此格式。"; return }
        busy = true; defer { busy = false }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try await Task.detached(priority: .userInitiated) { try readTransferBounded(url) }.value
            let rows = try APIKeyAccountTransfer.parse(data, expectedProviderID: expected)
            var seen = Set<String>()
            if let current = provider {
                for account in current.accounts {
                    if let secret = try SecretStore.shared.readRequired("provider-secret-\(account.secretRef)"), !secret.isEmpty {
                        seen.insert(secret)
                    }
                }
            }
            var duplicates = Set<UUID>()
            for entry in rows where !seen.insert(entry.secret).inserted { duplicates.insert(entry.id) }
            imported = rows
            duplicateIDs = duplicates
            selected = Set(rows.filter { !duplicates.contains($0.id) }.map(\.id))
            message = "已解析并预览凭据数量与名称；密钥不会显示、写日志或用于网络请求。"
        } catch {
            imported = []; selected.removeAll()
            message = "文件未导入：\(error.localizedDescription)"
        }
    }

    @MainActor private func makeExport() async {
        guard let expected = externalID, let current = provider else { message = "供应商已更改。"; return }
        busy = true; defer { busy = false }
        do {
            let keys = current.accounts.map(\.allowedModels)
            let limits = current.accounts.map(\.requestLimitPerMinute)
            let concurrencyLimits = current.accounts.map(\.maxConcurrentRequests)
            try APIKeyAccountTransfer.validatePlainExport(allowlists: keys, requestLimits: limits,
                concurrencyLimits: concurrencyLimits)
            var keysToExport: [(String, String, Bool)] = []
            for account in current.accounts {
                guard let secret = try SecretStore.shared.readRequired("provider-secret-\(account.secretRef)"), !secret.isEmpty else {
                    if account.enabled { throw GatewayFailure(409, "启用账户 \(account.name) 的钥匙串凭据缺失；未生成不完整导出。") }
                    continue
                }
                guard current.serviceKind == nil, account.copilotIdentity == nil,
                      ProviderCredentialPolicy.validAPIKey(secret) else {
                    throw GatewayFailure(422, "专用授权凭据不能导出为 API Key。请使用完整加密备份。")
                }
                keysToExport.append((account.name, secret, account.enabled))
            }
            let data = try APIKeyAccountTransfer.export(providerID: expected, providerName: current.name, keys: keysToExport)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("AllIn-API-Keys-\(UUID().uuidString).json")
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            exportURL = url
            message = "已生成包含明文凭据的迁移文件。使用后请妥善存储或删除共享副本。"
        } catch { message = "导出失败：\(error.localizedDescription)" }
    }

    @MainActor private func commitImport() {
        guard importRestrictionReason == nil else { message = importRestrictionReason; return }
        guard let expected = externalID else { message = "供应商已更改；请重新预览。"; return }
        let batch = imported.filter { selected.contains($0.id) && !duplicateIDs.contains($0.id) }
        guard !batch.isEmpty else { message = "没有新账户可导入。"; return }
        busy = true; defer { busy = false }
        do {
            let result = try store.importTransferredAPIKeys(batch, providerID: expected, intoProvider: providerID)
            imported = []; selected.removeAll(); duplicateIDs.removeAll()
            message = "导入完成：新增 \(result.added) 条，重复跳过 \(result.duplicates) 条。登录有效性仍需单独测试。"
        } catch { message = "导入失败：\(error.localizedDescription)" }
    }
}

private func readTransferBounded(_ url: URL) throws -> Data {
    let limit = APIKeyAccountTransfer.maximumBytes
    if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
       let size = attributes[.size] as? NSNumber, size.intValue > limit {
        throw GatewayFailure(413, "账号文件超过 4 MiB 限制")
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var data = Data()
    while true {
        let remaining = limit + 1 - data.count
        guard remaining > 0 else { throw GatewayFailure(413, "账号文件超过 4 MiB 限制") }
        let chunk = try handle.read(upToCount: min(64 * 1024, remaining)) ?? Data()
        if chunk.isEmpty { break }
        data.append(chunk)
        guard data.count <= limit else { throw GatewayFailure(413, "账号文件超过 4 MiB 限制") }
    }
    return data
}


private struct AccountTransferRow: View {
    let entry: TransferredAPIKey
    let isDuplicate: Bool
    @Binding var selected: Bool

    var body: some View {
        Toggle(isOn: $selected) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.label).lineLimit(1)
                if isDuplicate {
                    Text("此密钥已存在，导入时跳过")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("凭据已解析；未验证远端登录有效性")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .disabled(isDuplicate)
    }
}
