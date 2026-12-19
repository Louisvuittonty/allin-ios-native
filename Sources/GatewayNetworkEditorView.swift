import SwiftUI

struct GatewayNetworkEditorView: View {
    @ObservedObject var store: GatewayStore
    @State private var mode: GatewayNetworkMode
    @State private var host: String
    @State private var port: String
    @State private var message: String?
    @State private var showError = false

    init(store: GatewayStore) {
        self.store = store
        let policy = store.state.gateway.networkPolicy ?? GatewayNetworkPolicy()
        _mode = State(initialValue: policy.mode)
        _host = State(initialValue: policy.host)
        _port = State(initialValue: String(policy.port))
    }

    var body: some View {
        Form {
            Section("推理请求出口") {
                Picker("连接方式", selection: $mode) {
                    ForEach(GatewayNetworkMode.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .accessibilityIdentifier("inference-network-mode")
                if mode == .httpProxy {
                    TextField("代理主机（不含协议或账号）", text: $host)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("inference-proxy-host")
                    TextField("代理端口", text: $port)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("inference-proxy-port")
                }
            }
            Section {
                Button("保存") { save() }
                    .frame(maxWidth: .infinity, alignment: .center)
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            Section("范围与安全边界") {
                Text("仅影响新开始的网关推理请求；已在执行的请求继续使用原快照。登录、令牌刷新、模型发现和额度查询不受此设置影响。")
                Text("HTTP 代理使用无认证 CONNECT，保留目标 HTTPS 证书验证；代理失败不回退直连，也不会重放未知结果。不支持代理账号、密码、SOCKS 或自定义证书。")
                Text("回环上游始终本地直连。代理端口必须与网关监听端口不同，以保守防止自身循环。直连仅禁用会话代理，不会绕过系统 VPN；跟随系统模式的实际路径由 iOS 决定。")
                Text("代理地址存于本地配置并包含在加密备份中；不会记录到用量或请求日志。代理服务可见连接目标地址，请仅使用可信代理。")
            }
            .font(.footnote).foregroundStyle(.secondary)
        }
        .navigationTitle("推理网络出口")
        .alert("无法保存", isPresented: $showError) {
            Button("好", role: .cancel) {}
        } message: { Text(message ?? "网络配置无效") }
    }

    private func save() {
        do {
            guard let number = mode == .httpProxy ? Int(port) : 8080 else {
                throw GatewayFailure(422, "代理端口必须是 1–65535 的整数。")
            }
            let policy = GatewayNetworkPolicy(mode: mode,
                host: mode == .httpProxy ? host.trimmingCharacters(in: .whitespacesAndNewlines) : "",
                port: number)
            try store.commitNetworkPolicy(policy)
            message = "已保存；仅对后续推理请求生效。"
        } catch {
            message = "配置无效或保存失败；代理端口必须与网关端口不同，主机不得包含协议、路径或凭据。"
            showError = true
        }
    }
}
