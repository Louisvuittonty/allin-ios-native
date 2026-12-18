import SwiftUI
import Foundation

struct ProviderListView: View {
    @ObservedObject var store: GatewayStore
    @State private var search = ""
    @State private var editor: ProviderDraftTarget?
    @State private var copilotLogin = false

    private var visible: [Provider] {
        guard !search.isEmpty else { return store.state.providers }
        return store.state.providers.filter { $0.name.localizedCaseInsensitiveContains(search) || $0.endpoint.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeading(title: "模型供应商", subtitle: "兼容 OpenAI 与 Anthropic Messages 的 Base URL")
                if store.state.providers.isEmpty {
                    EmptyState(symbol: "server.rack", title: "还没有供应商", detail: "添加自定义 API，或从内置端点开始配置。密钥仅保存在本机钥匙串。")
                }
                ForEach(visible) { provider in ProviderCard(store: store, provider: provider) { editor = ProviderDraftTarget(provider: provider, isNew: false) } }
                if !visible.isEmpty { Text("供应商顺序用于模型发现；路由组可单独定义成员优先级。")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4) }
            }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 32)
        }
        .searchable(text: $search, prompt: "搜索供应商或端点")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { createCustom() } label: { Label("自定义 API", systemImage: "link") }
                    Button("GitHub Copilot（设备授权）") { copilotLogin = true }
                        .accessibilityIdentifier("add-copilot-device")
                    Divider()
                    ForEach(BuiltInProvider.allCases) { item in
                        Button(item.rawValue) { createBuiltIn(item) }
                    }
                } label: { Label("添加", systemImage: "plus") }
                .accessibilityLabel("添加供应商")
            }
        }
        .sheet(isPresented: $copilotLogin) {
            NavigationStack { CopilotLoginView(store: store, providerID: nil, replacing: nil) }
        }
        .sheet(item: $editor) { target in
            NavigationStack {
                ProviderEditorView(store: store, provider: target.provider, isNew: target.isNew)
            }.presentationDetents([.large]).presentationDragIndicator(.visible)
        }
    }

    private func createCustom() {
        var provider = Provider(name: "", endpoint: "")
        provider.accounts = [ProviderAccount(name: "API Key")]
        editor = ProviderDraftTarget(provider: provider, isNew: true)
    }
    private func createBuiltIn(_ item: BuiltInProvider) {
        var provider = Provider(name: item.rawValue, endpoint: item.endpoint, protocolKind: item.protocolKind)
        provider.accounts = [ProviderAccount(name: "API Key")]
        editor = ProviderDraftTarget(provider: provider, isNew: true)
    }
}

private struct ProviderDraftTarget: Identifiable {
    let provider: Provider
    let isNew: Bool
    var id: String { (isNew ? "new-" : "edit-") + provider.id }
}

private struct ProviderCard: View {
    @ObservedObject var store: GatewayStore
    let provider: Provider
    let edit: () -> Void
    @State private var accountTarget: AccountEditorTarget?
    @State private var addCopilotAccount = false

    private var current: Provider { store.state.providers.first(where: { $0.id == provider.id }) ?? provider }

    private func accountActivity(_ account: ProviderAccount) -> String {
        let rate = account.requestLimitPerMinute.map { " · 上限 \($0)/分" } ?? ""
        let concurrency = account.maxConcurrentRequests.map { " · 并发≤\($0)" } ?? ""
        let totals = "\(account.requestCount) 次请求 · \(account.failureCount) 次失败\(rate)\(concurrency)"
        guard let until = account.coolDownUntil, until > Date() else { return totals }
        return totals + " · 暂缓至 " + until.formatted(date: .omitted, time: .shortened)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(current.name).font(.headline)
                    Text(current.protocolKind.rawValue).font(.caption).foregroundStyle(.secondary)
            Text("账户选路 · \((current.accountRouting ?? .rotate).rawValue)")
                .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Toggle("启用供应商", isOn: Binding(get: { current.enabled }, set: { value in
                    var updated = current; updated.enabled = value; store.updateProvider(updated)
                })).labelsHidden().tint(.green).accessibilityLabel("启用\(current.name)")
                Button(action: edit) { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).accessibilityLabel("编辑\(current.name)")
            }
            Text(current.endpoint).font(.system(.footnote, design: .monospaced)).foregroundStyle(.secondary)
                .textSelection(.enabled).lineLimit(2)
            HStack {
                Label("模型 · \(current.models.count)", systemImage: "square.stack.3d.up")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text("\(current.accounts.filter(\.enabled).count) 个启用账户")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !current.models.isEmpty {
                Text(current.models.joined(separator: "  ·  "))
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3)
            }
            if current.serviceKind == nil {
                Section("账户 JSON 迁移") {
                    NavigationLink {
                        AccountTransferView(store: store, provider: current)
                    } label: {
                        Label("选择性导入 / 导出 API Key 与账户", systemImage: "arrow.left.arrow.right.doc.on.clipboard")
                    }
                }
            } else {
                Label("专用授权凭据仅支持完整加密备份，不能导出为普通 API Key JSON。", systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("账户").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button {
                        if current.serviceKind == .githubCopilot { addCopilotAccount = true }
                        else { accountTarget = AccountEditorTarget(provider: current, account: nil) }
                    } label: {
                        Label("添加账户", systemImage: "plus.circle")
                    }.font(.caption)
                }
                if current.accounts.isEmpty {
                    Text("尚无账户或凭据。添加账户并保存在钥匙串后才可转发请求。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(current.accounts) { account in
                    HStack(spacing: 10) {
                        Toggle(isOn: Binding(get: {
                            current.accounts.first(where: { $0.id == account.id })?.enabled ?? false
                        }, set: { enabled in
                            var updated = current
                            if let i = updated.accounts.firstIndex(where: { $0.id == account.id }) {
                                updated.accounts[i].enabled = enabled; store.updateProvider(updated)
                            }
                        })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.name).font(.subheadline)
                                Text(account.allowedModels.map { $0.isEmpty ? "无模型权限" : "限制 \($0.count) 个模型" } ?? "全部供应商模型")
                                    .font(.caption2).foregroundStyle(.secondary)
                                Text(accountActivity(account))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(account.coolDownUntil.map { $0 > Date() } == true ? .orange : .secondary)
                            }
                        }
                        Button { accountTarget = AccountEditorTarget(provider: current, account: account) } label: {
                            Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                        }.buttonStyle(.borderless).accessibilityLabel("编辑账户\(account.name)")
                    }.tint(.green)
                }
            }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            ModelSyncPanel(store: store, provider: current)
        }
        .glassCard()
        .sheet(isPresented: $addCopilotAccount) {
            NavigationStack { CopilotLoginView(store: store, providerID: current.id, replacing: nil) }
        }
        .sheet(item: $accountTarget) { target in
            NavigationStack {
                ProviderAccountEditor(store: store, provider: target.provider, account: target.account)
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
    }
}

private struct AccountEditorTarget: Identifiable {
    let provider: Provider
    let account: ProviderAccount?
    var id: String { "\(provider.id)-\(account?.id ?? "new")" }
}

struct ProviderEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: GatewayStore
    @State var provider: Provider
    private let originalProvider: Provider
    let isNew: Bool
    @State private var apiKey = ""
    @State private var manualModel = ""
    @State private var headersJSON: String
    @State private var modelAliasesJSON: String
    @State private var error: String?
    @State private var confirmDelete = false

    init(store: GatewayStore, provider: Provider, isNew: Bool) {
        self.store = store; self.originalProvider = provider; _provider = State(initialValue: provider); self.isNew = isNew
        let data = (try? JSONSerialization.data(withJSONObject: provider.defaultHeaders, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        _headersJSON = State(initialValue: String(data: data, encoding: .utf8) ?? "{}")
        let aliasData = (try? JSONSerialization.data(withJSONObject: provider.modelAliases ?? [:], options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        _modelAliasesJSON = State(initialValue: String(data: aliasData, encoding: .utf8) ?? "{}")
    }

    var body: some View {
        Form {
            Section("供应商") {
                TextField("名称", text: $provider.name)
                    .textInputAutocapitalization(.words)
                TextField("API Base URL", text: $provider.endpoint)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(provider.serviceKind != nil)
                if let message = EndpointPolicy.validate(provider.endpoint) {
                    Label(message, systemImage: "lock.shield").font(.footnote).foregroundStyle(.orange)
                }
                Picker("协议", selection: $provider.protocolKind) {
                    ForEach(ProviderProtocol.allCases) { kind in Text(kind.rawValue).tag(kind) }
                }.disabled(provider.serviceKind != nil)
                Picker("账户选路", selection: Binding(get: { provider.accountRouting ?? .rotate }, set: { provider.accountRouting = $0 })) {
                    ForEach(AccountRoutingStrategy.allCases) { strategy in Text(strategy.rawValue).tag(strategy) }
                }
                Text((provider.accountRouting ?? .rotate).explanation)
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("启用供应商", isOn: $provider.enabled)
            }
            if provider.serviceKind == nil { Section("账户密钥") {
                if provider.accounts.isEmpty {
                    Text("请使用供应商页面的账户操作添加凭据。")
                } else {
                    SecureField("API Key（留空则保留现有值）", text: $apiKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("密钥通过系统钥匙串保存；不进入配置文件、日志或此页回显。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } }
            if provider.serviceKind == nil { Section("自定义请求头") {
                Text("仅接受安全的普通文本请求头；Authorization、API Key、Cookie、Host、代理及传输头均禁止覆盖。")
                    .font(.footnote).foregroundStyle(.secondary)
                TextEditor(text: $headersJSON)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 100)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityLabel("自定义请求头 JSON 对象")
                Text("填写 JSON 对象，例如 {\"HTTP-Referer\": \"https://example.com\"}。")
                    .font(.caption).foregroundStyle(.secondary)
            } }
            Section("模型") {
                if provider.models.isEmpty { Text("尚未选择模型。模型发现不会自动启用。")
                    .font(.footnote).foregroundStyle(.secondary) }
                ForEach(provider.models, id: \.self) { model in
                    HStack { Text(model).font(.system(.body, design: .monospaced)); Spacer()
                        Button(role: .destructive) { provider.models.removeAll { $0 == model } } label: { Image(systemName: "minus.circle") }
                            .accessibilityLabel("移除模型 \(model)")
                    }
                }
                HStack {
                    TextField("手动填写模型 ID", text: $manualModel).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("添加") { addManualModel() }.disabled(manualModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if provider.models.isEmpty { Text("也可在供应商详情中安全同步候选列表，再逐个选取。")
                    .font(.footnote).foregroundStyle(.secondary) }
            }
            Section("模型别名") {
                Text("将客户端使用的别名映射为一个已启用的上游模型 ID。调用格式为供应商 ID/别名；网关目录只公开可用账户可访问的别名。")
                    .font(.footnote).foregroundStyle(.secondary)
                TextEditor(text: $modelAliasesJSON)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 90)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityLabel("模型别名 JSON 对象")
                Text("JSON 对象格式：{\"fast\": \"actual-model-id\"}。别名不可包含斜线，目标必须存在于上方模型列表。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("认证集成") {
                if provider.serviceKind == .githubCopilot {
                    Label("GitHub 设备授权 · 原生文本 Chat 实验适配", systemImage: "checkmark.shield")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("端点和协议头已固定。请从账户设置重新授权；工具、媒体、Responses 和真实额度同步暂不支持。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Label("此供应商只支持 API Key。除独立 Copilot 设备授权入口外，其他专用授权尚未实现。", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.red) } }
            if !isNew {
                Section { Button("删除供应商", role: .destructive) { confirmDelete = true } }
            }
        }
        .navigationTitle(isNew ? "添加供应商" : "编辑供应商")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("保存") { save() }.disabled(!canSave) }
        }
        .confirmationDialog("删除此供应商及其账户密钥？相关路由成员也会移除。", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除供应商", role: .destructive) { store.deleteProvider(provider.id); dismiss() }
        }
    }

    private var canSave: Bool {
        !provider.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && EndpointPolicy.validate(provider.endpoint) == nil
    }
    private func parsedDefaultHeaders() throws -> [String: String] {
        let trimmed = headersJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = Data((trimmed.isEmpty ? "{}" : trimmed).utf8)
        guard let values = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              values.count <= 128,
              values.allSatisfy({ $0.value is String }) else {
            throw GatewayFailure(422, "自定义请求头必须是最多 128 项的 JSON 字符串对象。")
        }
        let headers = values.mapValues { $0 as! String }
        try GatewayOutboundPolicy.validateDefaultHeaders(headers)
        return headers
    }

    private func parsedModelAliases() throws -> [String: String] {
        let trimmed = modelAliasesJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = Data((trimmed.isEmpty ? "{}" : trimmed).utf8)
        guard let values = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              values.count <= 128,
              values.allSatisfy({ $0.value is String }) else {
            throw GatewayFailure(422, "模型别名必须是最多 128 项的 JSON 字符串对象。")
        }
        return values.mapValues { $0 as! String }
    }

    private func addManualModel() {
        let candidate = manualModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty && !provider.models.contains(candidate) { provider.models.append(candidate) }
        manualModel = ""
    }
    private func save() {
        guard canSave else { error = "供应商名称或 Base URL 无效。"; return }
        var saved = provider
        saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.endpoint = saved.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let editedHeaders: [String: String]
        let editedAliases: [String: String]
        do {
            editedHeaders = try parsedDefaultHeaders()
            editedAliases = try parsedModelAliases()
        } catch let failure as GatewayFailure {
            self.error = failure.message; return
        } catch {
            self.error = "供应商 JSON 配置无效，未保存。"; return
        }
        var aliasCandidate = provider
        aliasCandidate.modelAliases = editedAliases.isEmpty ? nil : editedAliases
        guard aliasCandidate.hasValidModelAliases else {
            self.error = "模型别名无效：最多 128 项，不可为空、含斜线/控制字符或与真实模型重名；目标必须映射到上方模型。"
            return
        }
        if !isNew {
            guard let current = store.state.providers.first(where: { $0.id == provider.id }) else {
                error = "供应商已被删除，无法保存；请取消并重新打开。"; return
            }
            // Apply only fields changed in this form; keep concurrent discovery/settings changes.
            saved = current
            if provider.name != originalProvider.name { saved.name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines) }
            if provider.endpoint != originalProvider.endpoint { saved.endpoint = provider.endpoint.trimmingCharacters(in: .whitespacesAndNewlines) }
            if provider.protocolKind != originalProvider.protocolKind { saved.protocolKind = provider.protocolKind }
            if provider.accountRouting != originalProvider.accountRouting { saved.accountRouting = provider.accountRouting }
            if provider.enabled != originalProvider.enabled { saved.enabled = provider.enabled }
            if provider.models != originalProvider.models { saved.models = provider.models }
            if editedAliases != (originalProvider.modelAliases ?? [:]) { saved.modelAliases = editedAliases.isEmpty ? nil : editedAliases }
            if editedHeaders != originalProvider.defaultHeaders { saved.defaultHeaders = editedHeaders }
        } else {
            saved.defaultHeaders = editedHeaders
            saved.modelAliases = editedAliases.isEmpty ? nil : editedAliases
        }
        if isNew && saved.accounts.isEmpty { saved.accounts = [ProviderAccount(name: "API Key")] }
        var stagedCredentialRef: String?
        var previousCredentialRef: String?
        if !apiKey.isEmpty {
            guard saved.serviceKind == nil, ProviderCredentialPolicy.validAPIKey(apiKey) else {
                self.error = "此字段只接受普通 API Key，不能粘贴授权 JSON 或设备会话。"; return
            }
            guard !saved.accounts.isEmpty else {
                self.error = "当前供应商没有可绑定密钥的账户。"; return
            }
            previousCredentialRef = saved.accounts[0].secretRef
            let newRef = "api-key-\(UUID().uuidString.lowercased())"
            guard SecretStore.shared.write(apiKey, for: "provider-secret-\(newRef)") else {
                self.error = "无法保存钥匙串凭据。配置未保存，请重试。"; return
            }
            saved.accounts[0].secretRef = newRef
            saved.accounts[0].coolDownUntil = nil // Cooldown belongs to the previous key.
            stagedCredentialRef = newRef
        }
        do { try store.commitProvider(saved, allowCreate: isNew) }
        catch {
            if let stagedCredentialRef { _ = SecretStore.shared.delete("provider-secret-\(stagedCredentialRef)") }
            self.error = "供应商未提交：\(error.localizedDescription)"; return
        }
        if let previousCredentialRef, previousCredentialRef != stagedCredentialRef {
            _ = SecretStore.shared.delete("provider-secret-\(previousCredentialRef)")
        }
        apiKey = ""
        dismiss()
    }
}

struct ProviderAccountEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: GatewayStore
    let provider: Provider
    let account: ProviderAccount?
    @State private var name: String
    @State private var key = ""
    @State private var enabled: Bool
    @State private var restrictModels: Bool
    @State private var allowedModels: Set<String>
    @State private var rpmLimit: String
    @State private var concurrentLimit: String
    @State private var deleteConfirm = false
    @State private var credentialError: String?
    @State private var reauthorizeCopilot = false

    init(store: GatewayStore, provider: Provider, account: ProviderAccount?) {
        self.store = store; self.provider = provider; self.account = account
        _name = State(initialValue: account?.name ?? "API Key")
        _enabled = State(initialValue: account?.enabled ?? true)
        _restrictModels = State(initialValue: account?.allowedModels != nil)
        _allowedModels = State(initialValue: Set(account?.allowedModels ?? []))
        _rpmLimit = State(initialValue: String(account?.requestLimitPerMinute ?? 0))
        _concurrentLimit = State(initialValue: String(account?.maxConcurrentRequests ?? 0))
    }

    private var currentProvider: Provider { store.state.providers.first(where: { $0.id == provider.id }) ?? provider }
    private var currentAccount: ProviderAccount? {
        guard let account else { return nil }
        return currentProvider.accounts.first(where: { $0.id == account.id }) ?? account
    }
    private var modelOptions: [String] { Array(Set(currentProvider.models).union(allowedModels)).sorted() }
    private func modelBinding(_ model: String) -> Binding<Bool> {
        Binding(get: { allowedModels.contains(model) }, set: { selected in
            if selected { allowedModels.insert(model) } else { allowedModels.remove(model) }
        })
    }
    var body: some View {
        Form {
            Section("账户") {
                TextField("账户名称", text: $name)
                if provider.serviceKind == .githubCopilot {
                    LabeledContent("授权身份", value: currentAccount?.copilotIdentity?.login ?? "未知")
                    Button("重新进行 GitHub 设备授权") { reauthorizeCopilot = true }
                    Text("专用凭据不能查看或粘贴替换；重新授权保留模型权限及 RPM/并发限制。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    SecureField("API Key（留空保留当前密钥）", text: $key).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Toggle("启用账户", isOn: $enabled)
                Text("凭据存于钥匙串，不显示、不记录日志。多账户可用于轮换。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("模型权限") {
                Toggle("限制可用模型", isOn: $restrictModels)
                if restrictModels {
                    Text("仅允许此 API Key 请求下列精确模型 ID。未勾选模型时，该账户不会用于推理。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if modelOptions.isEmpty {
                        Text("此供应商还没有模型目录；请先同步或手动添加模型。")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    ForEach(modelOptions, id: \.self) { model in
                        Toggle(model, isOn: modelBinding(model))
                            .font(.system(.footnote, design: .monospaced))
                    }
                } else {
                    Text("此账户可用于供应商下所有已公开模型；旧版账户默认使用此设置。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("账户速率与并发") {
                TextField("每分钟请求上限（0 表示不限）", text: $rpmLimit)
                    .keyboardType(.numberPad).textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("按每个 API Key 单独统计滚动 60 秒窗口；达到上限时本地返回 429，并尝试其他可用账户。应用重启后窗口重置；范围为 0–10,000。")
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("同时请求上限（0 表示不限）", text: $concurrentLimit)
                    .keyboardType(.numberPad).textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("每个凭据单独限制正在处理的请求数；达到上限时优先尝试同供应商其他账户，否则本地返回 429。仅在应用进程运行期间生效；范围为 0–32。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let credentialError {
                Section { Text(credentialError).font(.footnote).foregroundStyle(.red) }
            }
            if currentAccount != nil {
                Section("运行统计") {
                    LabeledContent("请求", value: "\(currentAccount?.requestCount ?? 0)")
                    LabeledContent("失败", value: "\(currentAccount?.failureCount ?? 0)")
                    Text("401/403 暂缓 5 分钟，429 暂缓 1 分钟；网络结果不明不会自动重试。")
                        .font(.caption2).foregroundStyle(.secondary)
                    if let until = currentAccount?.coolDownUntil, until > Date() {
                        LabeledContent("冷却", value: until.formatted(date: .omitted, time: .shortened))
                        Button("清除冷却状态") {
                            if let accountID = currentAccount?.id {
                                store.clearAccountCooldown(providerID: provider.id, accountID: accountID)
                            }
                        }
                    } else {
                        LabeledContent("冷却", value: "未冷却")
                    }
                }
                Section { Button("删除账户", role: .destructive) { deleteConfirm = true } }
            }
        }
        .navigationTitle(account == nil ? "添加账户" : "账户设置")
        .sheet(isPresented: $reauthorizeCopilot) {
            NavigationStack { CopilotLoginView(store: store, providerID: provider.id, replacing: currentAccount) }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("保存") { save() }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
        }
        .confirmationDialog("删除账户及其钥匙串凭据？", isPresented: $deleteConfirm, titleVisibility: .visible) {
            Button("删除账户", role: .destructive) { remove() }
        }
    }
    private func save() {
        guard var current = store.state.providers.first(where: { $0.id == provider.id }) else {
            credentialError = "供应商已被删除，无法保存账户。"; return
        }
        var item: ProviderAccount
        if let account {
            guard let existing = current.accounts.first(where: { $0.id == account.id }) else {
                credentialError = "账户已被移除，无法用旧表单恢复。"; return
            }
            item = existing
        } else { item = ProviderAccount(name: name) }
        item.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        item.enabled = enabled
        let limitText = rpmLimit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedLimit = Int(limitText), (0...10_000).contains(parsedLimit) else {
            credentialError = "账户每分钟请求上限必须是 0–10,000 的整数。"
            return
        }
        item.requestLimitPerMinute = parsedLimit == 0 ? nil : parsedLimit
        guard item.hasValidRateLimit else {
            credentialError = "账户每分钟请求上限无效。"
            return
        }
        let concurrencyText = concurrentLimit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedConcurrency = Int(concurrencyText), (0...32).contains(parsedConcurrency) else {
            credentialError = "账户同时请求上限必须是 0–32 的整数。"
            return
        }
        item.maxConcurrentRequests = parsedConcurrency == 0 ? nil : parsedConcurrency
        guard item.hasValidConcurrencyLimit else {
            credentialError = "账户同时请求上限无效。"
            return
        }
        item.allowedModels = restrictModels ? allowedModels.sorted() : nil
        guard item.hasValidModelAllowlist else {
            credentialError = "账户模型范围无效或超过 1,000 个限制。"
            return
        }
        var previousCredentialRef: String?
        var stagedCredentialRef: String?
        if !key.isEmpty {
            guard current.serviceKind == nil, ProviderCredentialPolicy.validAPIKey(key), CopilotCredential.decode(key) == nil else {
                credentialError = "此字段只接受普通 API Key，不能粘贴专用授权凭据。"; return
            }
            previousCredentialRef = account?.secretRef
            let newRef = "api-key-\(UUID().uuidString.lowercased())"
            guard SecretStore.shared.write(key, for: "provider-secret-\(newRef)") else {
                credentialError = "无法保存钥匙串凭据。账户未保存，请重试。"; return
            }
            item.secretRef = newRef
            item.coolDownUntil = nil // A cooldown belongs to the replaced credential, not its successor.
            stagedCredentialRef = newRef
        } else if enabled {
            do {
                guard let existing = try SecretStore.shared.readRequired("provider-secret-\(item.secretRef)"),
                      ProviderCredentialPolicy.valid(provider: current, account: item, secret: existing) else {
                    credentialError = "启用账户必须先配置类型正确、可读取的凭据。"; return
                }
            } catch {
                credentialError = "钥匙串暂不可访问，未保存账户状态。"; return
            }
        }
        if let i = current.accounts.firstIndex(where: { $0.id == item.id }) { current.accounts[i] = item }
        else { current.accounts.append(item) }
        do { try store.commitProvider(current, allowCreate: false) }
        catch {
            if let stagedCredentialRef { _ = SecretStore.shared.delete("provider-secret-\(stagedCredentialRef)") }
            credentialError = "账户未提交：\(error.localizedDescription)"; return
        }
        if let previousCredentialRef, previousCredentialRef != stagedCredentialRef {
            _ = SecretStore.shared.delete("provider-secret-\(previousCredentialRef)")
        }
        key = ""
        dismiss()
    }
    private func remove() {
        guard let account,
              var current = store.state.providers.first(where: { $0.id == provider.id }),
              let existing = current.accounts.first(where: { $0.id == account.id }) else {
            credentialError = "供应商或账户已被移除；没有进行更改。"; return
        }
        current.accounts.removeAll { $0.id == existing.id }
        do { try store.commitProvider(current, allowCreate: false) }
        catch { credentialError = "账户未删除：\(error.localizedDescription)"; return }
        guard SecretStore.shared.delete("provider-secret-\(existing.secretRef)") else {
            credentialError = "账户已从配置删除，但钥匙串清理未确认；网关不会再使用此密钥，请检查系统存储。"
            return
        }
        dismiss()
    }
}

private struct ModelSyncPanel: View {
    @ObservedObject var store: GatewayStore
    let provider: Provider
    @State private var candidates: [String] = []
    @State private var query = ""
    @State private var isLoading = false
    @State private var message: String?
    @State private var testingModel: String?
    @State private var pendingTestModel: String?
    @State private var testResult: String?
    @State private var allowanceLoading = false
    @State private var allowanceMessage: String?

    private var filtered: [String] {
        guard !query.isEmpty else { return candidates }
        return candidates.filter { $0.localizedCaseInsensitiveContains(query) }
    }
    private var latest: Provider { store.state.providers.first(where: { $0.id == provider.id }) ?? provider }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("模型发现").font(.subheadline.weight(.semibold))
                    Text("仅在你点选“加入”后公开模型")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await sync() } } label: {
                    if isLoading { ProgressView() }
                    else { Label("同步候选", systemImage: "arrow.triangle.2.circlepath") }
                }.disabled(isLoading || !latest.accounts.contains(where: { account in
                    account.enabled && account.weight > 0 &&
                        (account.allowedModels == nil || !(account.allowedModels ?? []).isEmpty)
                }))
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(message.hasPrefix("已") ? .green : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !candidates.isEmpty {
                TextField("筛选候选模型", text: $query)
                    .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled()
                ForEach(filtered, id: \.self) { candidate in
                    HStack(spacing: 8) {
                        Text(candidate).font(.system(.caption, design: .monospaced)).lineLimit(1)
                        Spacer(minLength: 2)
                        if latest.models.contains(candidate) {
                            Label("已加入", systemImage: "checkmark.circle.fill")
                                .font(.caption2).foregroundStyle(.green)
                        } else {
                            Button("加入") { add(candidate) }.font(.caption.weight(.semibold))
                        }
                    }
                }
            }
            if latest.serviceKind == .githubCopilot {
                Text("实际生成请通过已启动的网关显式调用，不自动探测或调用；订阅额度仅在你点击只读检查后查询。")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    Task { await refreshCopilotAllowance() }
                } label: {
                    if allowanceLoading { ProgressView().controlSize(.small) }
                    else { Label("检查订阅额度（只读）", systemImage: "chart.bar.xaxis") }
                }
                .font(.caption)
                .disabled(allowanceLoading || isLoading)
                if let allowanceMessage {
                    Text(allowanceMessage).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !latest.models.isEmpty && latest.serviceKind == nil {
                Divider()
                Text("实际生成测试").font(.caption.weight(.semibold))
                ForEach(latest.models, id: \.self) { model in
                    HStack {
                        Text(model).font(.system(.caption2, design: .monospaced)).lineLimit(1)
                        Spacer(minLength: 4)
                        Button {
                            pendingTestModel = model
                        } label: {
                            if testingModel == model { ProgressView().controlSize(.small) }
                            else { Label("测试", systemImage: "bolt.horizontal.circle") }
                        }
                        .font(.caption2)
                        .disabled(testingModel != nil || !latest.accounts.contains(where: { account in
                            account.enabled && account.allows(model: model) &&
                                !(SecretStore.shared.read("provider-secret-\(account.secretRef)") ?? "").isEmpty
                        }))
                    }
                }
                if let testResult {
                    Text(testResult).font(.caption).foregroundStyle(testResult.hasPrefix("成功") ? .green : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .confirmationDialog("实际生成测试", isPresented: Binding(
                get: { pendingTestModel != nil },
                set: { if !$0 { pendingTestModel = nil } }
            ), titleVisibility: .visible) {
                Button("发送一次测试请求", role: .destructive) {
                    let model = pendingTestModel
                    pendingTestModel = nil
                    if let model { Task { await testConnection(model) } }
                }
                Button("取消", role: .cancel) { pendingTestModel = nil }
            } message: {
                Text("将向 \(latest.name) 的 \(pendingTestModel ?? "所选模型") 发送一次真实生成请求，可能产生费用或消耗额度。仅在你确认后发送；提示词固定且不会保存响应。")
            }
    }

    @MainActor private func refreshCopilotAllowance() async {
        guard !allowanceLoading else { return }
        let snapshot = latest
        guard snapshot.enabled, snapshot.serviceKind == .githubCopilot,
              snapshot.hasValidServiceConfiguration,
              let account = snapshot.accounts.first(where: { item in
                  item.enabled && item.weight > 0 && (item.allowedModels == nil || !(item.allowedModels ?? []).isEmpty) &&
                  ProviderCredentialPolicy.valid(provider: snapshot, account: item,
                      secret: SecretStore.shared.read("provider-secret-\(item.secretRef)"))
              }), let stored = SecretStore.shared.read("provider-secret-\(account.secretRef)"),
              let credential = CopilotCredential.decode(stored) else {
            allowanceMessage = "没有可用的 Copilot 授权账户。"
            return
        }
        allowanceLoading = true; allowanceMessage = nil
        defer { allowanceLoading = false }
        do {
            guard store.state.providers.first(where: { $0.id == snapshot.id }) == snapshot,
                  SecretStore.shared.read("provider-secret-\(account.secretRef)") == stored else {
                allowanceMessage = "配置或授权凭据已变化，未发送额度请求。"; return
            }
            let result = try await CopilotAPI().allowance(githubToken: credential.githubToken)
            guard store.state.providers.first(where: { $0.id == snapshot.id }) == snapshot,
                  SecretStore.shared.read("provider-secret-\(account.secretRef)") == stored else {
                allowanceMessage = "配置或授权凭据已变化，额度结果未应用。"; return
            }
            guard let result else {
                allowanceMessage = "GitHub 未返回可读取的额度数据；这不代表额度为零。"; return
            }
            let number: (Double) -> String = { value in
                let formatter = NumberFormatter(); formatter.numberStyle = .decimal
                formatter.maximumFractionDigits = 1; formatter.minimumFractionDigits = 0
                return formatter.string(from: NSNumber(value: value)) ?? "—"
            }
            let names = ["premium_interactions": "高级请求", "chat": "聊天", "completions": "代码补全"]
            var parts: [String] = []
            if let remaining = result.remaining {
                parts.append("余额：\(number(remaining)) \(result.unit.rawValue)")
            }
            parts += result.windows.map { window in
                let title = names[window.name] ?? window.name
                let reset = window.resetAt.map { " · 重置 \($0)" } ?? ""
                return "\(title)：\(number(window.remainingPercent))%\(reset)"
            }
            allowanceMessage = parts.isEmpty
                ? "未报告可显示的额度；不能据此认定为零。"
                : "\(account.name) · \(parts.joined(separator: "；")) · 读取于 \(result.observedAt.formatted(date: .omitted, time: .shortened))"
        } catch let error as CopilotAuthError {
            allowanceMessage = error.localizedDescription
        } catch {
            allowanceMessage = "额度读取失败；未调用模型生成接口。"
        }
    }

    @MainActor private func sync() async {
        isLoading = true; message = nil
        defer { isLoading = false }
        if latest.serviceKind == .githubCopilot {
            let snapshot = latest
            guard snapshot.enabled, snapshot.hasValidServiceConfiguration,
                  let account = snapshot.accounts.first(where: { item in
                      item.enabled && item.weight > 0 && (item.allowedModels == nil || !(item.allowedModels ?? []).isEmpty) &&
                      ProviderCredentialPolicy.valid(provider: snapshot, account: item, secret: SecretStore.shared.read("provider-secret-\(item.secretRef)"))
                  }), let stored = SecretStore.shared.read("provider-secret-\(account.secretRef)") else {
                message = "没有可用的 Copilot 授权账户。"; return
            }
            do {
                let access = try await CopilotTokenBroker.shared.access(for: stored)
                let currentBeforeFetch = store.state.providers.first(where: { $0.id == snapshot.id })
                guard currentBeforeFetch == snapshot,
                      SecretStore.shared.read("provider-secret-\(account.secretRef)") == stored else {
                    message = "配置或授权凭据已变化，未发送目录请求。"; return
                }
                let ids = try await CopilotAPI().models(accessToken: access.token)
                let currentAfterFetch = store.state.providers.first(where: { $0.id == snapshot.id })
                guard currentAfterFetch == snapshot,
                      SecretStore.shared.read("provider-secret-\(account.secretRef)") == stored else {
                    message = "配置或授权凭据已变化，目录结果未应用。"; return
                }
                candidates = ids; message = "已读取 \(ids.count) 个候选；尚未自动加入。"
            } catch { message = "Copilot 目录同步失败，请检查授权或订阅；未调用生成接口。" }
            return
        }
        guard EndpointPolicy.validate(latest.endpoint) == nil else {
            message = "端点无效：仅 HTTPS，或明确的本机 loopback HTTP。"; return
        }
        do { try GatewayOutboundPolicy.validateDefaultHeaders(latest.defaultHeaders) }
        catch let failure as GatewayFailure { message = failure.message; return }
        catch { message = "自定义请求头无效，已拒绝请求。"; return }
        guard let account = latest.accounts.first(where: { item in
            item.enabled && item.weight > 0 && (item.allowedModels == nil || !(item.allowedModels ?? []).isEmpty) &&
                ProviderCredentialPolicy.valid(provider: latest, account: item, secret: SecretStore.shared.read("provider-secret-\(item.secretRef)"))
        }), let secret = SecretStore.shared.read("provider-secret-\(account.secretRef)"), !secret.isEmpty else {
            message = "没有已启用、配置有效且至少允许一个模型的 API Key 账户。"; return
        }
        let base = latest.endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + "/models") else { message = "无法构造模型列表地址。"; return }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in latest.defaultHeaders { request.setValue(value, forHTTPHeaderField: name) }
        if latest.protocolKind == .anthropic {
            request.setValue(secret, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 45
        let session = URLSession(configuration: configuration)
        do {
            let (stream, response) = try await session.bytes(for: request, delegate: NoRedirectDelegate())
            guard let http = response as? HTTPURLResponse else { session.invalidateAndCancel(); message = "上游没有返回 HTTP 响应。"; return }
            guard (200..<300).contains(http.statusCode) else {
                session.invalidateAndCancel()
                message = http.statusCode >= 300 && http.statusCode < 400
                    ? "模型列表重定向已拒绝；凭据不会转发到重定向地址。HTTP \(http.statusCode)"
                    : "模型列表请求失败（HTTP \(http.statusCode)）。"
                return
            }
            var data = Data()
            data.reserveCapacity(64 * 1024)
            for try await byte in stream {
                try Task.checkCancellation()
                guard data.count < 4 * 1024 * 1024 else {
                    session.invalidateAndCancel()
                    message = "模型列表超过 4 MiB 安全上限。"
                    return
                }
                data.append(byte)
            }
            session.finishTasksAndInvalidate()
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                message = "响应不是可识别的 JSON 模型列表。"; return
            }
            let rows = root["data"] as? [[String: Any]] ?? root["models"] as? [[String: Any]] ?? []
            guard rows.count <= 5000 else { message = "模型列表超过 5,000 项安全上限。"; return }
            let ids = Set(rows.compactMap { row -> String? in
                guard let raw = row["id"] as? String ?? row["name"] as? String else { return nil }
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty, value.utf8.count <= 512,
                      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
                return value
            })
            guard !ids.isEmpty else { message = "响应中未发现模型 ID；现有列表未改变。"; return }
            candidates = ids.sorted(); message = "已读取 \(ids.count) 个候选；尚未自动加入。"
        } catch {
            session.invalidateAndCancel()
            message = "同步失败：\(error.localizedDescription)"
        }
    }

    @MainActor private func testConnection(_ model: String) async {
        guard testingModel == nil else { return }
        testingModel = model; testResult = nil
        defer { testingModel = nil }
        let started = Date()
        guard let current = store.state.providers.first(where: { $0.id == provider.id }),
              current.enabled, current.serviceKind == nil, EndpointPolicy.validate(current.endpoint) == nil else {
            testResult = "测试未发送：供应商已删除、停用或端点不安全。"; return
        }
        guard let account = current.accounts.first(where: { item in
            item.enabled && item.allows(model: model) &&
                ProviderCredentialPolicy.valid(provider: current, account: item, secret: SecretStore.shared.read("provider-secret-\(item.secretRef)"))
        }), let secret = SecretStore.shared.read("provider-secret-\(account.secretRef)"), !secret.isEmpty else {
            testResult = "没有已启用、已配置且获准使用该模型的 API Key 账户。"; return
        }
        do {
            let kind = try GatewayProtocol.provider(current.protocolKind)
            let body: [String: Any]
            switch kind {
            case .chat:
                body = ["model": model, "messages": [["role": "user", "content": "Reply with exactly OK." ]], "max_tokens": 16, "stream": false]
            case .responses:
                body = ["model": model, "input": "Reply with exactly OK.", "max_output_tokens": 16, "stream": false]
            case .messages:
                body = ["model": model, "max_tokens": 16, "messages": [["role": "user", "content": "Reply with exactly OK." ]]]
            }
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            guard data.count <= 16 * 1024 else { throw GatewayFailure(413, "test request too large") }
            var request = try GatewayOutboundPolicy.request(provider: current, secret: secret, protocolKind: kind,
                body: data, streaming: false, incomingHeaders: [:], ownPort: UInt16(store.state.gateway.port),
                timeout: min(30, store.state.gateway.timeoutSeconds))
            request.timeoutInterval = 35
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 35
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let (stream, response) = try await session.bytes(for: request, delegate: NoRedirectDelegate())
            guard let http = response as? HTTPURLResponse else { testResult = "上游没有返回 HTTP 响应。"; return }
            guard (200..<300).contains(http.statusCode) else {
                if (300..<400).contains(http.statusCode) {
                    testResult = "重定向已拒绝，凭据未转发。HTTP \(http.statusCode)"; return
                }
                var errorData = Data()
                do {
                    for try await byte in stream {
                        try Task.checkCancellation()
                        if errorData.count >= 64 * 1024 { break }
                        errorData.append(byte)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Preserve the HTTP failure even when its optional body is truncated.
                }
                if let envelope = (try? JSONSerialization.jsonObject(with: errorData)) as? [String: Any],
                   let error = envelope["error"] as? [String: Any],
                   let code = error["code"] as? String {
                    switch code {
                    case "context_length_exceeded": testResult = "上游上下文超限；服务商 tokenizer 与本机粗略估算不同。"
                    case "model_not_found": testResult = "模型不存在，或当前账户无权访问。"
                    case "insufficient_quota": testResult = "上游账户额度不足。"
                    case "rate_limit_exceeded": testResult = "上游已限流；本次未重试。"
                    default: testResult = "上游拒绝（HTTP \(http.statusCode)，代码 \(String(code.prefix(80)))）；未自动重试。"
                    }
                } else {
                    testResult = http.statusCode >= 300 && http.statusCode < 400
                        ? "重定向已拒绝，凭据未转发。HTTP \(http.statusCode)"
                        : "上游拒绝请求，HTTP \(http.statusCode)；不会自动重试。"
                }
                return
            }
            guard let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
                  contentType.contains("json") else {
                testResult = "HTTP \(http.statusCode)，但响应不是 JSON；未判断为可用。"; return
            }
            var responseData = Data()
            for try await byte in stream {
                try Task.checkCancellation()
                guard responseData.count < 1024 * 1024 else {
                    testResult = "响应超过 1 MiB 安全上限。"; return
                }
                responseData.append(byte)
            }
            guard let object = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
                testResult = "HTTP \(http.statusCode)，响应 JSON 无效。"; return
            }
            let hasText: Bool
            switch kind {
            case .chat:
                let choices = object["choices"] as? [[String: Any]] ?? []
                let message = choices.first?["message"] as? [String: Any]
                hasText = (message?["content"] as? String)?.isEmpty == false
            case .responses:
                let output = object["output_text"] as? String ?? ""
                hasText = !output.isEmpty || (object["output"] as? [[String: Any]])?.contains(where: { item in
                    (item["content"] as? [[String: Any]])?.contains(where: { ($0["text"] as? String)?.isEmpty == false }) == true
                }) == true
            case .messages:
                hasText = (object["content"] as? [[String: Any]])?.contains(where: { ($0["text"] as? String)?.isEmpty == false }) == true
            }
            guard hasText else { testResult = "HTTP \(http.statusCode)，但未返回可识别的文本完成内容。"; return }
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            testResult = "成功 · \(current.name) / \(model) · \(milliseconds) ms。测试请求已发送且可能计费；未保存提示词或响应。"
        } catch is CancellationError {
            testResult = "测试已取消；上游是否处理请求未知，不会自动重试。"
        } catch let failure as GatewayFailure {
            testResult = "请求未发送：\(failure.message)"
        } catch {
            testResult = "连接失败或结果未知：\(error.localizedDescription)。不会自动重试。"
        }
    }

    private func add(_ candidate: String) {
        var updated = latest
        guard !updated.models.contains(candidate) else { return }
        updated.models.append(candidate)
        store.updateProvider(updated)
        message = "已加入 \(candidate)；该模型现在会被公开。"
    }
}

