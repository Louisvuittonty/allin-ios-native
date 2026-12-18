import SwiftUI

struct ParameterOverrideEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: GatewayStore
    @State private var enabled: Bool
    @State private var rulesText: String
    @State private var saveError: String?

    init(store: GatewayStore) {
        self.store = store
        let policy = store.state.gateway.parameterOverrides ?? ParameterOverridePolicy()
        _enabled = State(initialValue: policy.enabled)
        let data = try? JSONEncoder.allIn.encode(policy.rules)
        _rulesText = State(initialValue: policy.rules.isEmpty ? "" : data.flatMap { String(data: $0, encoding: .utf8) } ?? "")
    }

    private var draft: ParameterOverridePolicy? {
        guard let rules = try? ParameterOverridePolicy.decodeRules(rulesText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "[]" : rulesText) else { return nil }
        let policy = ParameterOverridePolicy(enabled: enabled, rules: rules)
        return policy.isValid ? policy : nil
    }

    var body: some View {
        Form {
            Section("全局生成参数") {
                HStack {
                    Text("启用参数覆写")
                    Spacer()
                    Toggle("启用参数覆写", isOn: $enabled)
                        .labelsHidden().toggleStyle(.switch).fixedSize()
                        .accessibilityLabel("启用参数覆写")
                        .accessibilityIdentifier("parameter-override-enabled")
                }
                Text("按入口协议匹配，所有供应商和路由组共用。每条规则设置或删除一个允许的生成参数；与当前值相同或删除不存在的字段不计为改写。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            rulesSection
            pathsSection
            safetySection
            if let saveError { Section { Text(saveError).font(.footnote).foregroundStyle(.red) } }
        }
        .navigationTitle("参数覆写")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }.accessibilityIdentifier("parameter-override-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存", action: save).disabled(draft == nil)
                    .accessibilityIdentifier("parameter-override-save")
            }
        }
    }

    private var rulesSection: some View {
        Section("JSON 规则数组") {
            ParameterRulesTextView(text: $rulesText)
                .frame(minHeight: 200)
            Text("最多 64 条、32768 编码字节；同一协议与路径不得重复。启用时至少一条规则。")
                .font(.caption).foregroundStyle(.secondary)
            if draft == nil {
                Text("规则无效或启用时为空。请核对协议、路径、参数类型、范围及重复字段。")
                    .font(.footnote).foregroundStyle(.orange)
            }
            Text("设置示例：[{\"protocol\":\"chat\",\"path\":\"temperature\",\"action\":\"set\",\"value\":0.25}]")
                .font(.system(.caption, design: .monospaced))
            Text("删除示例：[{\"protocol\":\"responses\",\"path\":\"temperature\",\"action\":\"delete\"}]（删除规则不带 value）")
                .font(.system(.caption, design: .monospaced))
        }
    }

    private var pathsSection: some View {
        Section("允许的路径") {
            ForEach(ParameterProtocol.allCases) { kind in
                VStack(alignment: .leading, spacing: 5) {
                    Text(kind.rawValue).font(.subheadline.weight(.semibold))
                    Text(ParameterOverridePolicy.supportedPaths(kind).joined(separator: ", "))
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
            Text("reasoning effort：none、minimal、low、medium、high、xhigh；text.verbosity：low、medium、high。seed 为 32 位有符号整数，top_k 为非负 32 位整数。")
                .font(.footnote).foregroundStyle(.secondary)
            Text("temperature：Chat/Responses 0–2，Messages 0–1；top_p 0–1；penalty −2–2；输出 token 为 1–2000000 的整数。stop 最多 16 个非空文本、合计 4096 UTF-8 字节。reasoning effort 和 verbosity 只接受列出的标准枚举，供应商仍可能不支持。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var safetySection: some View {
        Section("边界与隐私") {
            Text("模型、消息、提示词、工具、流式、会话、认证、请求头及任意未知路径禁止覆写。嵌套路径遇到非对象父字段会拒绝请求，不会覆盖或删除整个对象。")
            Text("处理顺序：系统提示词 → 参数覆写 → 输出上限/上下文预算 → 隐私。这里设置较高输出值也不能突破网关输出上限。跨协议不支持的参数仍会拒绝，不会静默删除。")
            Text("仅记录是否实际改变请求，不记录规则值。规则保存在本机配置并包含在完整加密备份中；普通配置不是秘密保险库，请勿填写凭据。")
                .foregroundStyle(.orange)
        }.font(.footnote)
    }

    private func save() {
        guard let policy = draft else { return }
        do { try store.commitParameterOverrides(policy); dismiss() }
        catch { saveError = "保存失败，参数策略未应用。请检查本地存储和配置状态。" }
    }
}
