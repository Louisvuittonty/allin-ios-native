import SwiftUI
import Charts
import Foundation

struct GovernanceView: View {
    @ObservedObject var store: GatewayStore
    @State private var confirmClear = false
    @State private var exportURL: URL?
    @State private var exportError: String?
    @State private var selectedDays = 30
    @State private var selectedProvider = "全部"

    private var providerOptions: [String] { ["全部"] + Set(store.state.usage.map(\.provider)).sorted() }
    private var filteredRows: [UsageRecord] {
        let cutoff = selectedDays == 0 ? nil : Calendar.current.date(byAdding: .day, value: -selectedDays, to: Date())
        return store.state.usage.filter { row in
            (cutoff == nil || row.time >= cutoff!) && (selectedProvider == "全部" || row.provider == selectedProvider)
        }.sorted { $0.time > $1.time }
    }
    private var daily: [DailyUsageBucket] { UsageAggregation.daily(filteredRows) }
    private var observedDaily: [DailyUsageBucket] { UsageAggregation.observedDailyTokens(filteredRows) }
    private var successful: Int { filteredRows.filter { (200..<400).contains($0.statusCode) }.count }
    private var failures: Int { filteredRows.filter { $0.statusCode >= 400 }.count }
    private var filteredTokens: Int { UsageAggregation.observedTokenTotal(filteredRows) }
    private var filteredUnobservedTokenRecords: Int { UsageAggregation.unobservedTokenRecordCount(filteredRows) }

    private var hourlyChart: some View {
        Chart(UsageAggregation.hourly(filteredRows)) { bucket in
            BarMark(x: .value("本地小时", bucket.hour), y: .value("记录", bucket.recordCount))
                .foregroundStyle(bucket.failureCount > 0 ? Color.orange : Color.indigo)
                .cornerRadius(3)
        }
        .frame(height: 155)
        .chartXScale(domain: 0...23)
        .chartXAxis {
            AxisMarks(values: [0, 6, 12, 18, 23]) { value in
                AxisGridLine(); AxisTick()
                AxisValueLabel {
                    if let hour = value.as(Int.self) { Text(String(format: "%02d:00", hour)) }
                }
            }
        }
        .chartYAxis { AxisMarks(position: .leading) }
        .accessibilityLabel("24 小时请求记录分布（本机时区）")
        .accessibilityIdentifier("usage-hourly-records-chart")
    }

    private var hourlyUsageCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "24 小时请求记录分布", subtitle: "按本机时区汇总当前筛选的记录与路由尝试；不代表独立请求或账单")
            hourlyChart
            if filteredRows.isEmpty {
                Text("当前筛选条件下暂无记录；24 个小时桶均为 0。")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("usage-hourly-empty")
            } else {
                Text("橙色表示该小时包含失败记录。明细含路由尝试，Token 只统计上游明确回报的记录；未观测用量不会当作 0 Token。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .glassCard()
    }

    private var dailyUsageCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "每日请求记录", subtitle: "按本机时区汇总筛选范围内的请求与路由尝试")
            if daily.isEmpty {
                Text("暂无用量记录；产生请求后图表会在这里显示。")
                    .font(.subheadline).foregroundStyle(.secondary).frame(height: 90, alignment: .center)
            } else {
                Chart(daily) { item in
                    BarMark(x: .value("日期", item.date, unit: .day), y: .value("记录", item.recordCount))
                        .foregroundStyle(.indigo.gradient).cornerRadius(5)
                }
                .frame(height: 190)
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) }
                .chartYAxis { AxisMarks(position: .leading) }
                Divider()
                Text("每日已观测 Token").font(.subheadline.weight(.medium))
                if observedDaily.isEmpty {
                    Text("此范围无上游明确回报的 Token 数据；未知用量不会显示为 0。")
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text("未观测用量不会作为 0 Token 计入曲线。")
                        .font(.caption2).foregroundStyle(.secondary)
                    Chart(observedDaily) { item in
                        LineMark(x: .value("日期", item.date, unit: .day), y: .value("已观测 Token", item.observedTokens))
                            .foregroundStyle(.cyan).interpolationMethod(.catmullRom)
                        PointMark(x: .value("日期", item.date, unit: .day), y: .value("已观测 Token", item.observedTokens))
                            .foregroundStyle(.cyan)
                    }
                    .frame(height: 150)
                    .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) }
                }
            }
        }
        .glassCard()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                SectionHeading(title: "用量与治理", subtitle: "仅展示此设备网关实际保存的记录")
                HStack(spacing: 12) {
                    Picker("时间", selection: $selectedDays) {
                        Text("7 天").tag(7); Text("30 天").tag(30); Text("90 天").tag(90); Text("全部").tag(0)
                    }.pickerStyle(.menu)
                    Picker("供应商", selection: $selectedProvider) {
                        ForEach(providerOptions, id: \.self) { Text($0).tag($0) }
                    }.pickerStyle(.menu)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 12) {
                    MetricTile(title: "记录数", value: formatCount(filteredRows.count), symbol: "arrow.left.arrow.right", tint: .indigo)
                    MetricTile(title: "已观测 Token", value: formatCount(filteredTokens), symbol: "number", tint: .purple)
                }
                Text("当前筛选中 \(formatCount(filteredUnobservedTokenRecords)) 条记录未观测到 Token 用量；汇总仅包含上游明确回报值。")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 5)
                    .accessibilityIdentifier("usage-token-observation-note")
                HStack(spacing: 12) {
                    MetricTile(title: "成功响应", value: formatCount(successful), symbol: "checkmark.circle", tint: .green)
                    MetricTile(title: "失败响应", value: formatCount(failures), symbol: "xmark.circle", tint: failures > 0 ? .orange : .secondary)
                }
                hourlyUsageCard
                dailyUsageCard

                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading(title: "请求明细", subtitle: "最多显示最新 50 条；诊断仅含有限事实，不含提示词或错误文本；响应不代表计费或最终送达")
                    if filteredRows.isEmpty {
                        Text("当前筛选条件下没有请求记录。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(filteredRows.prefix(50))) { row in
                            HStack(alignment: .top, spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(row.provider) · \(row.model)")
                                        .font(.subheadline.weight(.medium)).lineLimit(2)
                                    Text(row.time.formatted(date: .numeric, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                    if !row.note.isEmpty {
                                        Text(row.note).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                                    }
                                    Text(row.tokenUsageObserved == true ? "输入 \(row.inputTokens) · 输出 \(row.outputTokens)" : "Token 用量未观测")
                                        .font(.caption2).foregroundStyle(.secondary)
                                    if let attempt = row.attemptNumber {
                                        Text("路由尝试 #\(attempt)").font(.caption2).foregroundStyle(.secondary)
                                    }
                                    if let ttft = row.timeToFirstByteMs {
                                        Text("首字节 \(ttft) ms").font(.caption2).foregroundStyle(.secondary)
                                    }
                                    if let streamCompleted = row.streamCompleted {
                                        Text(streamCompleted ? "流式完成" : "流式中断").font(.caption2)
                                            .foregroundStyle(streamCompleted ? .green : .orange)
                                    }
                                    if let executionState = row.executionState {
                                        Text(executionState.displayName).font(.caption2)
                                            .foregroundStyle(executionState == .responseObserved ? .secondary : .orange)
                                    }
                                    if let responsePhase = row.responsePhase {
                                        Text(responsePhase.displayName).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    if let failureKind = row.failureKind {
                                        Text(failureKind.displayName).font(.caption2).foregroundStyle(.orange)
                                    }
                                }
                                Spacer(minLength: 4)
                                VStack(alignment: .trailing, spacing: 4) {
                                    Text(String(row.statusCode)).font(.system(.caption, design: .monospaced).weight(.bold))
                                        .foregroundStyle((200..<400).contains(row.statusCode) ? .green : .orange)
                                    Text("\(row.durationMs) ms").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            if row.id != filteredRows.prefix(50).last?.id { Divider() }
                        }
                    }
                }.glassCard()

                VStack(alignment: .leading, spacing: 12) {
                    SectionHeading(title: "记录管理", subtitle: "CSV 支持当前筛选或全部历史")
                    Button {
                        exportError = nil
                        exportURL = store.exportCSV(records: filteredRows)
                        if exportURL == nil { exportError = "CSV 生成失败，请重试。" }
                    } label: {
                        Label("准备导出当前筛选 CSV", systemImage: "doc.badge.arrow.up")
                            .frame(maxWidth: .infinity).padding(.vertical, 4)
                    }.buttonStyle(.borderedProminent)
                    if selectedDays != 0 || selectedProvider != "全部" {
                        Button("准备导出全部历史 CSV") { exportURL = store.exportCSV() }
                            .font(.footnote)
                    }
                    if let url = exportURL {
                        ShareLink(item: url, subject: Text("All In 用量 CSV"), preview: SharePreview("All In 用量记录")) {
                            Label("分享已生成的 CSV", systemImage: "square.and.arrow.up")
                        }
                    }
                    if let exportError {
                        Text(exportError).font(.footnote).foregroundStyle(.red)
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
        .onChange(of: store.state.usage.last?.id) { _, _ in
            exportURL = nil
            exportError = nil
        }
        .confirmationDialog("清除所有用量记录？此操作不可撤销。", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清除记录", role: .destructive) { exportURL = nil; store.clearUsage() }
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
    private var preview: String {
        guard !sample.isEmpty else { return "" }
        do {
            try PrivacySession.validate(settings)
            if !settings.enabled { return sample }
            var activeSession = PrivacySession(settings: settings)
            var output = try activeSession.redactText(sample)
            for token in activeSession.replacements.keys { output = output.replacingOccurrences(of: token, with: "[redacted]") }
            return output
        } catch {
            return "隐私规则无效：\(error.localizedDescription)"
        }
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
                    Toggle("居民身份证号", isOn: binding(\.maskNationalIDs)).tint(.green)
                    Toggle("银行卡号", isOn: binding(\.maskBankCards)).tint(.green)
                    Toggle("固定电话", isOn: binding(\.maskLandlines)).tint(.green)
                    Text("银行卡规则匹配 16–19 位连续数字串；不代表已验证卡号有效性。输入不满足数字边界时不会匹配。")
                        .font(.caption).foregroundStyle(.secondary)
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
                    Text("沙盒直接调用网关 PrivacySession；匹配内容显示为 [redacted]。无效规则会显示校验错误，文本始终留在此设备内存中。")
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
        var updated = settings
        if !updated.customPatterns.contains(newPattern) { updated.customPatterns.append(newPattern) }
        do {
            try PrivacySession.validate(updated)
            store.updatePrivacy { $0 = updated }
            newPattern = ""
            patternError = nil
        } catch {
            patternError = "正则表达式无效，未保存：\(error.localizedDescription)"
        }
    }
    private func removePattern(at index: Int) {
        var updated = settings; updated.customPatterns.remove(at: index)
        store.updatePrivacy { $0 = updated }
    }
}
