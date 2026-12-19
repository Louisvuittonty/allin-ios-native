import SwiftUI
import UIKit

struct CopilotLoginView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject var store: GatewayStore
    @State private var target: CopilotLoginTarget
    @StateObject private var model = CopilotLoginModel()
    @State private var saveError: String?

    init(store: GatewayStore, providerID: String?, replacing: ProviderAccount?) {
        self.store = store
        _target = State(initialValue: CopilotLoginTarget(providerID: providerID, replacing: replacing))
    }

    var body: some View {
        Form {
            Section("GitHub Copilot · 设备授权") {
                Text("实验性专用适配：仅对原生 Responses、非流式、无状态的纯文本请求开放；工具、图片、Responses 流式和 opaque 推理状态仍不支持。Chat 文本/SSE 维持现有路径。")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("授权后保存长期 GitHub 凭据到系统钥匙串；短期 Copilot 访问令牌仅在进程内缓存并按过期时间更新。取消或关闭此页会丢弃本次未保存授权。")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("使用 Android 参考实现的公开客户端标识及 Copilot 内部接口，不代表 GitHub 官方支持本 App。需你自己的 Copilot 权限并遵守供应商条款；服务可能限制非官方客户端。")
                    .font(.footnote).foregroundStyle(.orange)
            }
            actionsSection
            if !model.message.isEmpty {
                Section("状态") { Text(model.message).font(.footnote).accessibilityIdentifier("copilot-auth-status") }
            }
            if let identity = model.identity {
                Section("待保存账号") {
                    LabeledContent("GitHub", value: identity.login)
                    Text("本次只核验授权，不进行生成、不消耗模型测试额度。保存后请先同步模型候选，再手动选择启用。目录可见不保证每个模型都支持 Chat。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let saveError { Section { Text(saveError).foregroundStyle(.red).font(.footnote) } }
        }
        .navigationTitle("Copilot 授权")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { model.cancel(); dismiss() }.accessibilityIdentifier("copilot-login-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存账号", action: save).disabled(model.phase != .ready)
                    .accessibilityIdentifier("copilot-login-save")
            }
        }
        .onDisappear { model.cancel() }
    }

    private var actionsSection: some View {
        Section("由你主动开始") {
            switch model.phase {
            case .idle, .cancelled, .failed:
                Button("同意并申请设备授权码") { saveError = nil; model.start() }
                    .accessibilityIdentifier("copilot-login-start")
                Text("点击后仅联系固定 GitHub 授权端点。没有后台自动登录、自动领取奖励或隐式生成。")
                    .font(.caption).foregroundStyle(.secondary)
            case .requesting, .checking:
                ProgressView(model.phase == .requesting ? "申请设备码" : "核验访问权限")
                Button("停止授权", role: .cancel) { model.cancel() }
            case .waiting:
                Text(model.userCode).font(.title.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("copilot-user-code")
                Button("复制设备码") { UIPasteboard.general.string = model.userCode }
                if let url = model.verificationURL {
                    Button("打开 GitHub 授权页面") { openURL(url) }
                }
                Button("停止授权", role: .cancel) { model.cancel() }
            case .retryCheck:
                Button("重试账号权限检查") { model.retryCheck() }
                Button("放弃本次授权", role: .cancel) { model.cancel() }
            case .ready:
                Label("可保存到钥匙串", systemImage: "checkmark.shield")
            }
        }
    }

    private func save() {
        guard let credential = model.credentialForCommit() else { return }
        do {
            _ = try store.commitCopilotLogin(credential, target: target, providerName: "GitHub Copilot")
            model.cancel(); dismiss()
        } catch { saveError = "账号未保存。原账号可能已变化，或钥匙串/配置不可写；请取消后重新打开。" }
    }
}
