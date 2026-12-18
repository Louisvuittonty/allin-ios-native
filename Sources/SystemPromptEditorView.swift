import SwiftUI

struct SystemPromptEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: GatewayStore
    @State private var policy: SystemPromptPolicy
    @State private var saveError: String?

    init(store: GatewayStore) {
        self.store = store
        _policy = State(initialValue: store.state.gateway.systemPrompt ?? SystemPromptPolicy())
    }

    var body: some View {
        Form {
            Section("全局请求中间件") {
                HStack {
                    Text("启用系统提示词")
                    Spacer()
                    Toggle("启用系统提示词", isOn: $policy.enabled)
                        .labelsHidden().toggleStyle(.switch).fixedSize()
                        .accessibilityLabel("启用系统提示词")
                        .accessibilityIdentifier("system-prompt-enabled")
                }
                Picker("合并顺序", selection: $policy.mode) {
                    ForEach(SystemPromptMode.allCases) { mode in Text(mode.displayName).tag(mode) }
                }
                Text("启用后会影响所有供应商和路由组请求，不是按账号开关。只合并，不替换已有指令。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("提示词正文") {
                TextEditor(text: $policy.text)
                    .frame(minHeight: 180)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityLabel("系统提示词正文")
                    .accessibilityIdentifier("system-prompt-text")
                Text("\(policy.text.utf8.count) / \(SystemPromptPolicy.maximumTextBytes) UTF-8 字节")
                    .font(.caption).foregroundStyle(.secondary)
                if !policy.isValid {
                    Text("启用时不可留空；最多 16384 UTF-8 字节，只允许正常文本、换行和制表符。")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
            behaviorSection
            if let saveError { Section { Text(saveError).font(.footnote).foregroundStyle(.red) } }
        }
        .navigationTitle("系统提示词")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }.accessibilityIdentifier("system-prompt-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存", action: save).disabled(!policy.isValid)
                    .accessibilityIdentifier("system-prompt-save")
            }
        }
    }

    private var behaviorSection: some View {
        Section("处理范围与隐私") {
            Text("Chat 合并首条 system 消息；Messages 合并顶层 system；Responses 合并 instructions。其余消息、工具和文本块元数据保持不变。不支持的指令形状会在派发前拒绝，不会悄悄丢弃。")
            Text("注入内容先计入上下文预算，再通过现有隐私规则；规则命中时仍遵守流式请求限制。响应头、用量明细和 CSV 仅标记已应用，不保存正文。")
            Text("正文保存在本机配置，并包含在完整加密备份中。普通配置文件本身不是加密保险库，请勿填写 API Key、账号口令等秘密。")
                .foregroundStyle(.orange)
        }.font(.footnote)
    }

    private func save() {
        do { try store.commitSystemPrompt(policy); dismiss() }
        catch { saveError = "保存失败，设置未应用。请检查配置及本地存储状态后重试。" }
    }
}
