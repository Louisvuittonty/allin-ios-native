import SwiftUI

struct WordGuardEditorView: View {
    @ObservedObject var store: GatewayStore
    @State private var enabled: Bool
    @State private var mode: WordGuardMode
    @State private var wordsText: String
    @State private var patternsText: String
    @State private var maskWith: String
    @State private var message: String?
    @State private var showError = false

    init(store: GatewayStore) {
        self.store = store
        let current = store.state.gateway.wordGuard ?? WordGuardPolicy()
        _enabled = State(initialValue: current.enabled)
        _mode = State(initialValue: current.mode)
        _wordsText = State(initialValue: current.words.joined(separator: "\n"))
        _patternsText = State(initialValue: current.patterns.map(\.pattern).joined(separator: "\n"))
        _maskWith = State(initialValue: current.maskWith)
    }

    var body: some View {
        Form {
            Section("关键词防护") {
                Toggle("启用请求防护", isOn: $enabled)
                    .accessibilityIdentifier("word-guard-enabled")
                Picker("命中处理", selection: $mode) {
                    ForEach(WordGuardMode.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                if mode == .mask {
                    TextField("替换文本", text: $maskWith)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            Section("字面关键词") {
                TextEditor(text: $wordsText)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 120)
                    .accessibilityIdentifier("word-guard-words")
                Text("每行一个；大小写不敏感。最多 256 个，每个最多 256 个 UTF-8 字节。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("正则表达式（可选）") {
                TextEditor(text: $patternsText)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 100)
                    .accessibilityIdentifier("word-guard-patterns")
                Text("每行一个 ICU 正则表达式。表达式会在保存时编译校验；最多 64 个。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Button("保存") { save() }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .disabled(store.persistenceBlocked || store.restoreRecoveryBlocked)
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            Section("安全边界") {
                Text("此策略只扫描 Chat、Messages 和 Responses 请求中的 system/user/developer 文本。打码模式会在发送前替换命中内容；拒绝模式会在派发前返回 422。启用时拒绝流式请求，因为响应跨 SSE 分块过滤尚未实现，避免边界处泄漏关键词。不会修改工具、图片或 opaque reasoning 字段。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("关键词防护")
        .alert("无法保存", isPresented: $showError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(message ?? "配置无效")
        }
    }

    private func save() {
        let words = normalizedLines(wordsText)
        let patterns = normalizedLines(patternsText).map { WordGuardPattern(pattern: $0) }
        let policy = WordGuardPolicy(enabled: enabled, mode: mode, words: words, patterns: patterns,
                                     maskWith: maskWith)
        do {
            try store.commitWordGuard(policy)
            message = enabled ? "已保存；流式请求会被安全拒绝。" : "已关闭关键词防护。"
        } catch {
            message = error.localizedDescription
            showError = true
        }
    }

    private func normalizedLines(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
