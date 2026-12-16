import SwiftUI
import UIKit

struct AccessView: View {
    @ObservedObject var store: GatewayStore
    @State private var search = ""
    @State private var copied = false

    private var baseURL: String { "http://127.0.0.1:\(store.state.gateway.port)/v1" }
    private var exposed: [(id: String, name: String, owner: String)] {
        var values: [(String, String, String)] = []
        for provider in store.state.providers where provider.enabled && provider.accounts.contains(where: \.enabled) {
            for model in provider.models { values.append(("\(provider.id)/\(model)", model, provider.name)) }
        }
        for group in store.state.groups where group.enabled { values.append(("group/\(group.id)", group.name, "路由组")) }
        return values.filter { search.isEmpty || $0.0.localizedCaseInsensitiveContains(search) || $0.1.localizedCaseInsensitiveContains(search) || $0.2.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                SectionHeading(title: "连接你的客户端", subtitle: "OpenAI-compatible · Anthropic Messages")
                VStack(alignment: .leading, spacing: 14) {
                    Label("API Base URL", systemImage: "link").font(.headline)
                    Text(baseURL).font(.system(.subheadline, design: .monospaced))
                        .textSelection(.enabled).lineLimit(2)
                    Button {
                        UIPasteboard.general.string = baseURL; copied = true
                    } label: { Label("复制地址", systemImage: "doc.on.doc").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                    Text("API Key 使用首页显示的网关密钥，而不是供应商密钥。局域网客户端需将 127.0.0.1 替换为此设备的局域网 IP。")
                        .font(.footnote).foregroundStyle(.secondary)
                    StatusPill(title: store.isRunning ? "网关运行中" : "请先启动网关", active: store.isRunning)
                }.glassCard()
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading(title: "协议入口")
                    endpoint("GET", "/v1/models", "模型发现（须携带网关密钥）")
                    endpoint("POST", "/v1/chat/completions", "OpenAI Chat Completions")
                    endpoint("POST", "/v1/messages", "Anthropic Messages")
                    endpoint("GET", "/api/health", "本地健康检查")
                    Text("跨协议仅保证网关已实现的文本字段转换；专用工具、音视频与完整事件流语义不能视为完整兼容。")
                        .font(.footnote).foregroundStyle(.secondary)
                }.glassCard()
                VStack(alignment: .leading, spacing: 12) {
                    SectionHeading(title: "已公开模型", subtitle: "精确 ID · 点击复制给客户端")
                    TextField("筛选模型 / 供应商", text: $search).textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if exposed.isEmpty {
                        Text(search.isEmpty ? "暂无公开模型。请在供应商页手动选入模型，或建立路由组。" : "没有匹配项。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ForEach(exposed, id: \.id) { model in
                            Button {
                                UIPasteboard.general.string = model.id; copied = true
                            } label: {
                                HStack(alignment: .top, spacing: 9) {
                                    Image(systemName: model.owner == "路由组" ? "arrow.triangle.branch" : "cube.transparent")
                                        .foregroundStyle(.indigo).padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(model.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                        Text(model.owner).font(.caption).foregroundStyle(.secondary)
                                        Text(model.id).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: "doc.on.doc").font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 5)
                            }.buttonStyle(.plain).accessibilityLabel("复制模型 ID \(model.name)")
                        }
                    }
                }.glassCard()
            }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 32)
        }
        .alert("已复制", isPresented: $copied) { Button("好", role: .cancel) {} }
    }

    private func endpoint(_ method: String, _ path: String, _ description: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(method).font(.system(.caption2, design: .monospaced).weight(.bold))
                .foregroundStyle(method == "GET" ? .green : .indigo).frame(width: 35, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(path).font(.system(.footnote, design: .monospaced))
                Text(description).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 2)
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: GatewayStore
    @State private var portText: String
    @State private var portMessage: String?
    @State private var confirmRotate = false

    init(store: GatewayStore) {
        self.store = store
        _portText = State(initialValue: String(store.state.gateway.port))
    }

    var body: some View {
        Form {
            Section("网关") {
                Toggle("网关运行中", isOn: Binding(get: { store.isRunning }, set: { _ in store.toggleGateway() }))
                HStack {
                    TextField("端口", text: $portText).keyboardType(.numberPad)
                        .textInputAutocapitalization(.never)
                    Button("应用", action: applyPort)
                }
                Text("端口范围 1024–65535；若网关运行中，变更会重启监听。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let error = store.lastServerError, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.red)
                }
            }
            Section("请求限制") {
                Stepper(value: byteLimit, in: 1...128) {
                    LabeledContent("最大请求体", value: "\(byteLimit.wrappedValue) MB")
                }
                Stepper(value: timeout, in: 5...600, step: 5) {
                    LabeledContent("请求超时", value: "\(timeout.wrappedValue) 秒")
                }
                Stepper(value: requestLimit, in: 0...100_000, step: 100) {
                    LabeledContent("每分钟限流", value: requestLimit.wrappedValue == 0 ? "不限" : "\(requestLimit.wrappedValue) 次")
                }
                Stepper(value: concurrency, in: 1...256) {
                    LabeledContent("最大并发", value: "\(concurrency.wrappedValue)")
                }
                Toggle("接受不带供应商前缀的模型名", isOn: Binding(
                    get: { store.state.gateway.allowBareModelNames },
                    set: { value in store.updateGateway { $0.allowBareModelNames = value } }
                ))
                Text("纯模型名可能在多个供应商中重复；关闭时客户端应使用 providerID/model 或 group/ID。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("密钥与网络") {
                Button("重新生成网关密钥", systemImage: "key.horizontal") { confirmRotate = true }
                Text("生成新密钥会立即使旧客户端凭据失效。供应商 API Key 与网关密钥分开存储。")
                    .font(.footnote).foregroundStyle(.secondary)
                Label("iOS 后台运行时间受系统限制；前台服务状态才可视为可靠。", systemImage: "iphone.gen3.radiowaves.left.and.right")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("说明") {
                NavigationLink("支持范围与限制", destination: LimitationsView())
                LabeledContent("数据位置", value: "此设备应用沙盒")
                Text("供应商 API Key 使用 iOS 钥匙串；网关设置、路由和用量记录保存在本地应用数据目录。")
                    .font(.footnote).foregroundStyle(.secondary)
                Label("加密备份 / 恢复尚未实现", systemImage: "externaldrive.badge.exclamationmark")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        .confirmationDialog("生成新的网关密钥？", isPresented: $confirmRotate, titleVisibility: .visible) {
            Button("重新生成密钥", role: .destructive) { store.rotateGatewayKey() }
        } message: {
            Text("所有使用旧密钥的客户端都需要更新配置。新密钥不会写入日志。")
        }
        .alert("端口未更改", isPresented: Binding(get: { portMessage != nil }, set: { if !$0 { portMessage = nil } })) {
            Button("好", role: .cancel) { portMessage = nil }
        } message: { Text(portMessage ?? "") }
    }

    private var byteLimit: Binding<Int> {
        Binding(get: { max(1, store.state.gateway.maxRequestBytes / (1024 * 1024)) }, set: { value in
            store.updateGateway { $0.maxRequestBytes = value * 1024 * 1024 }
        })
    }
    private var timeout: Binding<Int> {
        Binding(get: { store.state.gateway.timeoutSeconds }, set: { value in store.updateGateway { $0.timeoutSeconds = value } })
    }
    private var requestLimit: Binding<Int> {
        Binding(get: { store.state.gateway.requestsPerMinute }, set: { value in store.updateGateway { $0.requestsPerMinute = value } })
    }
    private var concurrency: Binding<Int> {
        Binding(get: { store.state.gateway.maxConcurrentRequests }, set: { value in store.updateGateway { $0.maxConcurrentRequests = value } })
    }
    private func applyPort() {
        guard let port = Int(portText), (1024...65535).contains(port) else {
            portMessage = "端口必须是 1024–65535 之间的整数。"; return
        }
        store.setPort(port); portText = String(port)
    }
}

struct LimitationsView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeading(title: "当前构建支持范围", subtitle: "明确区分可用路径与尚未实现能力")
                limitation("通用供应商", "OpenAI-compatible 与 Anthropic Messages API Key 端点；供应商管理、账户启停和候选模型按需发现。")
                limitation("路由", "顺序主备、轮询、低负载和手动策略配置；成员可启停、排序，模型 ID 可由用户选入。当前手动策略按顺序尝试，不支持单请求强制指定成员。")
                limitation("专用授权", "WorkBuddy、MiniMax 等服务的浏览器 OAuth、设备码登录、令牌刷新和专有会话还未接入。不会显示假登录按钮，也不会把 API Key 标成 OAuth。")
                limitation("协议边界", "专有工具调用、图像 / 音频 / 视频、供应商扩展字段及完整流式事件转换未承诺支持。仅支持当前网关实现的文本聊天兼容路径。")
                limitation("备份", "当前没有加密导入 / 导出能力。配置文件包含非凭据设置，API Key 分别保存在钥匙串；请勿手动分享应用沙盒数据。")
                limitation("运行环境", "网关在 iOS 应用进程内运行。系统可能挂起后台应用；本版本没有常驻后台服务保证。")
                Text("为未来的专用授权，供应商编辑流程预留 ProviderAuthenticationAdapter 集成边界；没有适配器实现前，界面不会启动外部授权流程。")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 5)
            }.padding(18)
        }
        .navigationTitle("支持范围")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func limitation(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }.glassCard()
    }
}
