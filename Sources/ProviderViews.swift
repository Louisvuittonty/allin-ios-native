import SwiftUI
import Foundation

struct ProviderListView: View {
    @ObservedObject var store: GatewayStore
    @State private var search = ""
    @State private var editor: ProviderDraftTarget?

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
                    Divider()
                    ForEach(BuiltInProvider.allCases) { item in
                        Button(item.rawValue) { createBuiltIn(item) }
                    }
                } label: { Label("添加", systemImage: "plus") }
                .accessibilityLabel("添加供应商")
            }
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

    private var current: Provider { store.state.providers.first(where: { $0.id == provider.id }) ?? provider }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(current.name).font(.headline)
                    Text(current.protocolKind.rawValue).font(.caption).foregroundStyle(.secondary)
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
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("账户").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button { accountTarget = AccountEditorTarget(provider: current, account: nil) } label: {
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
                        })) { Text(account.name).font(.subheadline) }
                        Button { accountTarget = AccountEditorTarget(provider: current, account: account) } label: {
                            Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                        }.buttonStyle(.borderless).accessibilityLabel("编辑账户\(account.name)")
                    }.tint(.green)
                }
            }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            ModelSyncPanel(store: store, provider: current)
        }
        .glassCard()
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
    let isNew: Bool
    @State private var apiKey = ""
    @State private var manualModel = ""
    @State private var headersJSON: String
    @State private var error: String?
    @State private var confirmDelete = false

    init(store: GatewayStore, provider: Provider, isNew: Bool) {
        self.store = store; _provider = State(initialValue: provider); self.isNew = isNew
        let data = (try? JSONSerialization.data(withJSONObject: provider.defaultHeaders, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        _headersJSON = State(initialValue: String(data: data, encoding: .utf8) ?? "{}")
    }

    var body: some View {
        Form {
            Section("供应商") {
                TextField("名称", text: $provider.name)
                    .textInputAutocapitalization(.words)
                TextField("API Base URL", text: $provider.endpoint)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                if let message = EndpointPolicy.validate(provider.endpoint) {
                    Label(message, systemImage: "lock.shield").font(.footnote).foregroundStyle(.orange)
                }
                Picker("协议", selection: $provider.protocolKind) {
                    ForEach(ProviderProtocol.allCases) { kind in Text(kind.rawValue).tag(kind) }
                }
                Toggle("启用供应商", isOn: $provider.enabled)
            }
            Section("账户密钥") {
                if provider.accounts.isEmpty {
                    Text("请使用供应商页面的账户操作添加凭据。")
                } else {
                    SecureField("API Key（留空则保留现有值）", text: $apiKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("密钥通过系统钥匙串保存；不进入配置文件、日志或此页回显。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("自定义请求头") {
                Text("仅接受安全的普通文本请求头；Authorization、API Key、Cookie、Host、代理及传输头均禁止覆盖。")
                    .font(.footnote).foregroundStyle(.secondary)
                TextEditor(text: $headersJSON)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 100)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityLabel("自定义请求头 JSON 对象")
                Text("填写 JSON 对象，例如 {\"HTTP-Referer\": \"https://example.com\"}。")
                    .font(.caption).foregroundStyle(.secondary)
            }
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
            Section("认证集成") {
                Label("本构建只支持 API Key 账户。供应商专用 OAuth / 浏览器登录尚未实现。", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("未来认证集成应在此注入实际授权适配器；当前不会展示可点击的伪登录操作。")
                    .font(.footnote).foregroundStyle(.secondary)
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
        do {
            saved.defaultHeaders = try parsedDefaultHeaders()
        } catch let failure as GatewayFailure {
            self.error = failure.message; return
        } catch {
            self.error = "自定义请求头 JSON 无效，未保存。"; return
        }
        if !isNew {
            guard let current = store.state.providers.first(where: { $0.id == provider.id }) else {
                error = "供应商已被删除，无法保存；请取消并重新打开。"; return
            }
            // Account changes made elsewhere must not be overwritten by this form's snapshot.
            saved.accounts = current.accounts
        }
        if !apiKey.isEmpty {
            guard let original = provider.accounts.first,
                  saved.accounts.contains(where: { $0.id == original.id && $0.secretRef == original.secretRef }) else {
                error = "原账户已移除，请从账户页面重新配置凭据。"; return
            }
            guard SecretStore.shared.write(apiKey, for: "provider-secret-\(original.secretRef)") else {
                error = "无法保存钥匙串凭据。配置未保存，请重试。"; return
            }
        }
        if isNew { store.saveProvider(saved, apiKey: "") }
        else { store.updateProvider(saved) }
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
    @State private var deleteConfirm = false
    @State private var credentialError: String?

    init(store: GatewayStore, provider: Provider, account: ProviderAccount?) {
        self.store = store; self.provider = provider; self.account = account
        _name = State(initialValue: account?.name ?? "API Key")
        _enabled = State(initialValue: account?.enabled ?? true)
    }
    var body: some View {
        Form {
            Section("账户") {
                TextField("账户名称", text: $name)
                SecureField("API Key（留空保留当前密钥）", text: $key).textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("启用账户", isOn: $enabled)
                Text("凭据存于钥匙串，不显示、不记录日志。多账户可用于轮换。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let credentialError {
                Section { Text(credentialError).font(.footnote).foregroundStyle(.red) }
            }
            if let account {
                Section("运行统计") {
                    LabeledContent("请求", value: "尚不可用")
                    LabeledContent("失败", value: "尚不可用")
                }
                Section { Button("删除账户", role: .destructive) { deleteConfirm = true } }
            }
        }
        .navigationTitle(account == nil ? "添加账户" : "账户设置")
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
        if !key.isEmpty {
            guard SecretStore.shared.write(key, for: "provider-secret-\(item.secretRef)") else {
                credentialError = "无法保存钥匙串凭据。账户未保存，请重试。"; return
            }
        }
        if let i = current.accounts.firstIndex(where: { $0.id == item.id }) { current.accounts[i] = item }
        else { current.accounts.append(item) }
        store.updateProvider(current)
        key = ""
        dismiss()
    }
    private func remove() {
        guard let account,
              var current = store.state.providers.first(where: { $0.id == provider.id }),
              let existing = current.accounts.first(where: { $0.id == account.id }) else {
            credentialError = "供应商或账户已被移除；没有进行更改。"; return
        }
        SecretStore.shared.delete("provider-secret-\(existing.secretRef)")
        current.accounts.removeAll { $0.id == existing.id }
        store.updateProvider(current)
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
    @State private var testResult: String?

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
                }.disabled(isLoading || !latest.accounts.contains(where: \.enabled))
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
            if !latest.models.isEmpty {
                Divider()
                Text("实际生成测试").font(.caption.weight(.semibold))
                ForEach(latest.models, id: \.self) { model in
                    HStack {
                        Text(model).font(.system(.caption2, design: .monospaced)).lineLimit(1)
                        Spacer(minLength: 4)
                        Button {
                            Task { await testConnection(model) }
                        } label: {
                            if testingModel == model { ProgressView().controlSize(.small) }
                            else { Label("测试", systemImage: "bolt.horizontal.circle") }
                        }
                        .font(.caption2)
                        .disabled(testingModel != nil)
                    }
                }
                if let testResult {
                    Text(testResult).font(.caption).foregroundStyle(testResult.hasPrefix("成功") ? .green : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @MainActor private func sync() async {
        isLoading = true; message = nil
        defer { isLoading = false }
        guard EndpointPolicy.validate(latest.endpoint) == nil else {
            message = "端点无效：仅 HTTPS，或明确的本机 loopback HTTP。"; return
        }
        do { try GatewayOutboundPolicy.validateDefaultHeaders(latest.defaultHeaders) }
        catch let failure as GatewayFailure { message = failure.message; return }
        catch { message = "自定义请求头无效，已拒绝请求。"; return }
        guard let account = latest.accounts.first(where: { item in
            item.enabled && !(SecretStore.shared.read("provider-secret-\(item.secretRef)") ?? "").isEmpty
        }), let secret = SecretStore.shared.read("provider-secret-\(account.secretRef)"), !secret.isEmpty else {
            message = "没有已启用且已配置密钥的账户。"; return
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
            let ids = Set(rows.compactMap { ($0["id"] as? String ?? $0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty })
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
              current.enabled, EndpointPolicy.validate(current.endpoint) == nil else {
            testResult = "测试未发送：供应商已删除、停用或端点不安全。"; return
        }
        guard let account = current.accounts.first(where: { item in
            item.enabled && !(SecretStore.shared.read("provider-secret-\(item.secretRef)") ?? "").isEmpty
        }), let secret = SecretStore.shared.read("provider-secret-\(account.secretRef)"), !secret.isEmpty else {
            testResult = "没有已启用且已配置的 API Key 账户。"; return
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
                testResult = http.statusCode >= 300 && http.statusCode < 400
                    ? "重定向已拒绝，凭据未转发。HTTP \(http.statusCode)"
                    : "上游拒绝请求，HTTP \(http.statusCode)；不会自动重试。"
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

