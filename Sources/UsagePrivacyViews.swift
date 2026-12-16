import SwiftUI
import Charts
import Foundation

private struct DailyUsage: Identifiable {
    let date: Date
    let requests: Int
    let tokens: Int
    var id: Date { date }
}

struct GovernanceView: View {
    @ObservedObject var store: GatewayStore
    @State private var confirmClear = false

    private var daily: [DailyUsage] {
        let grouped = Dictionary(grouping: store.state.usage) { Calendar.current.startOfDay(for: $0.time) }
        return grouped.map { day, rows in
            DailyUsage(date: day, requests: rows.count,
                       tokens: rows.reduce(0) { $0 + $1.inputTokens + $1.outputTokens })
        }.sorted { $0.date < $1.date }
    }
    private var successful: Int { store.state.usage.filter { (200..<400).contains($0.statusCode) }.count }
    private var failures: Int { store.state.usage.filter { $0.statusCode >= 400 }.count }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                SectionHeading(title: "用量与治理", subtitle: "仅展示此设备网关实际保存的记录")
                HStack(spacing: 12) {
                    MetricTile(title: "请求记录", value: formatCount(store.state.usage.count), symbol: "arrow.left.arrow.right", tint: .indigo)
                    MetricTile(title: "Token 合计", value: formatCount(store.totalTokens), symbol: "number", tint: .purple)
                }
                HStack(spacing: 12) {
                    MetricTile(title: "成功响应", value: formatCount(successful), symbol: "checkmark.circle", tint: .green)
                    MetricTile(title: "失败响应", value: formatCount(failures), symbol: "xmark.circle", tint: failures > 0 ? .orange : .secondary)
                }
                VStack(alignment: .leading, spacing: 12) {
                    SectionHeading(title: "每日请求", subtitle: "仅有实际请求记录的日期会显示")
                    if daily.isEmpty {
                        Text("暂无用量记录；产生请求后图表会在这里显示。")
                            .font(.subheadline).foregroundStyle(.secondary).frame(height: 90, alignment: .center)
                    } else {
                        Chart(daily) { item in
                            BarMark(x: .value("日期", item.date, unit: .day), y: .value("请求", item.requests))
                                .foregroundStyle(.indigo.gradient).cornerRadius(5)
                        }
                        .frame(height: 190)
                        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) }
                        .chartYAxis { AxisMarks(position: .leading) }
                        Divider()
                        Text("累计 Token 趋势").font(.subheadline.weight(.medium))
                        Chart(daily) { item in
                            LineMark(x: .value("日期", item.date, unit: .day), y: .value("Token", item.tokens))
                                .foregroundStyle(.cyan).interpolationMethod(.catmullRom)
                            PointMark(x: .value("日期", item.date, unit: .day), y: .value("Token", item.tokens))
                                .foregroundStyle(.cyan)
                        }.frame(height: 150).chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) }
                    }
                }.glassCard()

                VStack(alignment: .leading, spacing: 12) {
                    SectionHeading(title: "记录管理", subtitle: "CSV 导出使用网关本地 usage 数据")
                    if let url = store.exportCSV() {
                        ShareLink(item: url, subject: Text("All In 用量 CSV"), preview: SharePreview("All In 用量记录")) {
                            Label("分享 / 导出 CSV", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity).padding(.vertical, 4)
                        }.buttonStyle(.borderedProminent)
                    } else {
                        Label("CSV 暂不可生成", systemImage: "exclamationmark.circle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button(role: .destructive) { confirmClear = true } label: {
                        Label("清除全部用量记录", systemImage: "trash")
                    }.disabled(store.state.usage.isEmpty)
                    Text("导出内容包括时间、供应商、模型、状态码、Token、耗时与备注。")
                        .font(.footnote).foregroundStyle(.secondary)
                }.glassCard()

                recentLogs
            }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 32)
        }
        .confirmationDialog("清除所有用量记录？此操作不可撤销。", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清除记录", role: .destructive) { store.clearUsage() }
        }
    }

    private var recentLogs: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "网关日志", subtitle: "仅显示已持久化的状态事件")
            if store.state.logLines.isEmpty {
                Text("暂无日志").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(Array(store.state.logLines.suffix(12).reversed().enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.glassCard()
    }
}

struct PrivacyView: View {
    @ObservedObject var store: GatewayStore
    @State private var sample = ""
    @State private var newPattern = ""
    @State private var patternError: String?

    private var settings: PrivacySettings { store.state.privacy }
    private var patterns: [String] {
        var values: [String] = []
        if settings.maskKeys { values += ["\\bsk-[A-Za-z0-9_-]{12,}\\b", "(?i)bearer\\s+[A-Za-z0-9._~-]{16,}"] }
        if settings.maskEmails { values.append("[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}") }
        if settings.maskPhones { values.append("(?<![0-9])1[3-9][0-9]{9}(?![0-9])") }
        values += settings.customPatterns
        return values
    }
    private var preview: String {
        guard settings.enabled, !sample.isEmpty else { return sample }
        var output = sample
        var replacements: [String: String] = [:]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let source = output as NSString
            let matches = regex.matches(in: output, range: NSRange(location: 0, length: source.length))
            for match in matches.reversed() {
                let original = source.substring(with: match.range)
                let token = "__ALLIN_PRIVATE_\(replacements.count)__"
                replacements[token] = original
                output = (output as NSString).replacingCharacters(in: match.range, with: token)
            }
        }
        for token in replacements.keys.sorted() { output = output.replacingOccurrences(of: token, with: "[redacted]") }
        return output
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                SectionHeading(title: "隐私保护", subtitle: "与网关实际请求体处理共用同一组正则规则")
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("启用隐私处理中间件", isOn: binding(\.enabled)).tint(.green)
                    Text("开启后，匹配的请求文本在发送到上游前会被替换为临时标记；响应会还原标记对应的原文。仅在本机内存处理中，不保存沙盒文本。")
                        .font(.footnote).foregroundStyle(.secondary)
                }.glassCard()
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeading(title: "内置规则")
                    Toggle("API Key 与 Bearer 凭据", isOn: binding(\.maskKeys)).tint(.green)
                    Toggle("电子邮件地址", isOn: binding(\.maskEmails)).tint(.green)
                    Toggle("中国大陆手机号", isOn: binding(\.maskPhones)).tint(.green)
                }.glassCard()

                VStack(alignment: .leading, spacing: 11) {
                    SectionHeading(title: "自定义正则", subtitle: "NSRegularExpression · 不匹配时原样保留")
                    HStack {
                        TextField("输入正则表达式", text: $newPattern)
                            .font(.system(.subheadline, design: .monospaced))
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("添加", action: addPattern).disabled(newPattern.isEmpty)
                    }
                    if let patternError {
                        Text(patternError).font(.caption).foregroundStyle(.red)
                    }
                    if settings.customPatterns.isEmpty {
                        Text("尚未添加自定义规则").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(settings.customPatterns.enumerated()), id: \.offset) { index, pattern in
                            HStack(alignment: .top) {
                                Text(pattern).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                Spacer(minLength: 4)
                                Button(role: .destructive) { removePattern(at: index) } label: {
                                    Image(systemName: "trash")
                                }.accessibilityLabel("删除规则")
                            }
                        }
                    }
                }.glassCard()

                VStack(alignment: .leading, spacing: 11) {
                    SectionHeading(title: "正则沙盒", subtitle: "仅在本机计算；不会发送、保存或写入日志")
                    TextEditor(text: $sample)
                        .font(.system(.body, design: .monospaced)).frame(minHeight: 120)
                        .scrollContentBackground(.hidden)
                        .padding(8).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .accessibilityLabel("待测试文本")
                    HStack {
                        Text("实际输出预览").font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(settings.enabled ? "处理中" : "中间件已关闭")
                            .font(.caption).foregroundStyle(settings.enabled ? .green : .secondary)
                    }
                    Text(sample.isEmpty ? "输入文本后显示实际规则结果。" : preview)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(sample.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                    Text("沙盒使用网关中的相同模式和大小写不敏感匹配。匹配无效的正则会被忽略，和运行时一致。")
                        .font(.caption).foregroundStyle(.secondary)
                }.glassCard()
            }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 32)
        }
    }

    private func binding(_ keyPath: WritableKeyPath<PrivacySettings, Bool>) -> Binding<Bool> {
        Binding(get: { store.state.privacy[keyPath: keyPath] }, set: { value in
            store.updatePrivacy { $0[keyPath: keyPath] = value }
        })
    }
    private func addPattern() {
        guard (try? NSRegularExpression(pattern: newPattern)) != nil else {
            patternError = "正则表达式无效，未保存。"; return
        }
        var updated = settings
        if !updated.customPatterns.contains(newPattern) { updated.customPatterns.append(newPattern) }
        store.updatePrivacy { $0 = updated }
        newPattern = ""; patternError = nil
    }
    private func removePattern(at index: Int) {
        var updated = settings; updated.customPatterns.remove(at: index)
        store.updatePrivacy { $0 = updated }
    }
}
