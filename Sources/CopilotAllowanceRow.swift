import SwiftUI

/// Keep the control outside the row toggle: checking a subscription must never enable an account.
struct CopilotAllowanceRow: View {
    @ObservedObject var checks: CopilotAllowanceChecks
    let target: CopilotAllowanceTarget
    let available: Bool
    let refresh: @MainActor () async -> Void
    @State private var countdown: Int?

    var body: some View {
        let status = checks.status(for: target)
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    login.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 2)
                    action(status).fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 4) { login; action(status) }
            }
            if !available {
                Text("当前配置不可查询，请检查账户启用状态和模型权限。")
                    .foregroundStyle(.secondary)
            } else {
                if let notice = status.phase.notice {
                    Label(notice, systemImage: status.phase == .unreported ? "info.circle" : "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let snapshot = status.snapshot {
                    CopilotAllowanceSnapshotView(snapshot: snapshot, historical: status.phase != .loaded)
                }
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 4)
        .task(id: status.retryAt) {
            // Only update the visible countdown. Expiry enables a button; it never performs I/O.
            while !Task.isCancelled {
                let seconds = checks.secondsRemaining(for: target)
                countdown = seconds
                guard seconds > 0 else { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private var login: some View {
        Text(verbatim: "@" + target.identity.login)
            .font(.caption.monospaced()).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .privacySensitive()
    }

    private func action(_ status: CopilotAllowanceChecks.Status) -> some View {
        let loading = status.phase == .loading
        let seconds = available ? (countdown ?? checks.secondsRemaining(for: target)) : 0
        let caption = seconds > 0 ? "\(seconds) 秒后可查" : "查询额度"
        return Button {
            Task { await refresh() }
        } label: {
            HStack(spacing: 5) {
                if loading { ProgressView().controlSize(.small) }
                else { Image(systemName: seconds > 0 ? "clock" : "chart.bar.xaxis") }
                Text(loading ? "查询中" : caption).monospacedDigit()
            }
            .fontWeight(.medium)
            .frame(minHeight: 30)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .disabled(!available || loading || seconds > 0)
        .accessibilityLabel("查询 \(target.identity.login) 订阅额度（只读）")
        .accessibilityIdentifier("copilot-allowance-\(target.accountID)")
        .accessibilityValue(loading ? "查询中" : caption)
    }
}

private extension CopilotAllowanceChecks.Phase {
    var notice: String? {
        switch self {
        case .idle, .loading, .loaded: return nil
        case .unreported: return "服务未报告可用额度，不能据此判断为零。"
        case .credentialUnavailable: return "无法读取匹配的授权信息，请检查此账户。"
        case .unauthorized: return "此账户的授权已失效，请在账户编辑页重新授权。"
        case .denied: return "服务拒绝了本次额度查询，请检查订阅与访问权限。"
        case .rateLimited: return "查询过于频繁，请稍后再试。"
        case .invalidResponse: return "无法识别服务返回的额度信息。"
        case .unavailable: return "暂时无法连接额度服务，请稍后再试。"
        case .cancelled: return "已取消此次查询。"
        }
    }
}

private struct CopilotAllowanceSnapshotView: View {
    let snapshot: CopilotAllowance
    let historical: Bool

    private var numberFormatter: NumberFormatter {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 1
        formatter.minimumFractionDigits = 0
        return formatter
    }

    private func number(_ value: Double) -> String {
        numberFormatter.string(from: NSNumber(value: value)) ?? "—"
    }

    private func unit(_ value: CopilotAllowanceUnit) -> String {
        switch value {
        case .percent: return "百分比"
        case .requests: return "请求"
        case .credits: return "额度"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: historical ? "clock.arrow.circlepath" : "checkmark.circle.fill")
                    .foregroundStyle(historical ? .orange : .green)
                Text(historical ? "保留的上次读数" : "刚读取的额度")
                    .fontWeight(.medium)
                Spacer(minLength: 4)
                Text(snapshot.observedAt.formatted(date: .omitted, time: .shortened))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            if let remaining = snapshot.remaining {
                Text("余额：\(number(remaining)) \(unit(snapshot.unit))")
                    .fontWeight(.medium)
            }
            ForEach(snapshot.windows, id: \.name) { window in
                HStack(spacing: 6) {
                    Text(window.name == "premium_interactions" ? "高级请求" :
                         window.name == "chat" ? "聊天" :
                         window.name == "completions" ? "代码补全" : window.name)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text("\(number(window.remainingPercent))%")
                        .monospacedDigit().fontWeight(.medium)
                    if let resetAt = window.resetAt {
                        Text("· \(resetAt)").foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(historical ? "保留的上次额度读数" : "当前额度读数")
    }
}
