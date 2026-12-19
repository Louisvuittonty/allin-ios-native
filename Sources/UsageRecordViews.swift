import SwiftUI

struct UsageRecordSummary: View {
    let row: UsageRecord
    var body: some View {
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
            UsageRecordDiagnosticLabels(row: row)
            if row.systemPromptApplied == true {
                Text("中间件 · 系统提示词已应用").font(.caption2).foregroundStyle(.secondary)
            }
            if row.parameterOverrideApplied == true {
                Text("中间件 · 生成参数已改写").font(.caption2).foregroundStyle(.secondary)
            }
            if row.wordGuardApplied == true {
                Text("中间件 · 关键词已打码").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

struct UsageRecordDiagnosticLabels: View {
    let row: UsageRecord
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let attempt = row.attemptNumber {
                Text("路由尝试 #\(attempt)").font(.caption2).foregroundStyle(.secondary)
            }
            if let ttft = row.timeToFirstByteMs {
                Text("首字节 \(ttft) ms").font(.caption2).foregroundStyle(.secondary)
            }
            if let streamCompleted = row.streamCompleted {
                Text(streamCompleted ? "流式协议传输完成（不代表生成成功）" : "流式协议传输中断").font(.caption2)
                    .foregroundStyle(streamCompleted ? .green : .orange)
            }
            if let responseTerminal = row.responseTerminal {
                Text("Responses 终态：\(responseTerminal.displayName)").font(.caption2)
                    .foregroundStyle(responseTerminal == .completed ? .green : .orange)
            }
            if let executionState = row.executionState {
                Text(executionState.displayName).font(.caption2)
                    .foregroundStyle(executionState == .responseObserved ? Color.secondary : Color.orange)
            }
            if let responsePhase = row.responsePhase {
                Text(responsePhase.displayName).font(.caption2).foregroundStyle(.secondary)
            }
            if let failureKind = row.failureKind {
                Text(failureKind.displayName).font(.caption2).foregroundStyle(.orange)
            }
        }
    }
}

struct UsageRecordStatus: View {
    let row: UsageRecord
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(String(row.statusCode)).font(.system(.caption, design: .monospaced).weight(.bold))
                .foregroundStyle((200..<400).contains(row.statusCode) ? Color.green : Color.orange)
            Text("\(row.durationMs) ms").font(.caption2).foregroundStyle(.secondary)
        }
    }
}
