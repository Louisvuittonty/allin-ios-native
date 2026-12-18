import SwiftUI
import UIKit

struct HomeView: View {
    @ObservedObject var store: GatewayStore
    @State private var revealKey = false
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("你的 AI · 一处接入")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                    Text("本地运行的多供应商 API 网关")
                        .font(.subheadline).foregroundStyle(.secondary)
                }.padding(.horizontal, 4)

                gatewayCard
                HStack(spacing: 12) {
                    MetricTile(title: "已启用供应商", value: "\(store.enabledProviderCount)", symbol: "server.rack", tint: .indigo)
                    MetricTile(title: "可用模型", value: "\(store.modelCount)", symbol: "sparkles.rectangle.stack", tint: .cyan)
                }
                HStack(spacing: 12) {
                    MetricTile(title: "24 小时记录", value: formatCount(store.totalRequests24h), symbol: "arrow.left.arrow.right", tint: .orange)
                    MetricTile(title: "24 小时已观测 Token", value: formatCount(store.totalObservedTokens24h), symbol: "number", tint: .purple)
                }
                Text("24 小时内有 \(formatCount(store.unobservedTokenRecords24h)) 条记录未观测到 Token 用量；汇总仅包含上游明确回报值。")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 5)
                if store.recentFailures > 0 {
                    Label("记录到 \(store.recentFailures) 次失败响应", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline).foregroundStyle(.orange).glassCard()
                }
                recentActivity
                Text("网关仅在应用运行时提供服务。iOS 不保证应用进入后台后仍可持续监听。")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 5)
            }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 30)
        }.scrollIndicators(.hidden)
    }

    private var gatewayCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("网关状态").font(.headline)
                    StatusPill(title: store.isRunning ? "运行中 · :\(store.state.gateway.port)" : "已停止", active: store.isRunning)
                        .accessibilityIdentifier("gateway-status")
                }
                Spacer()
                Toggle("网关", isOn: Binding(get: { store.isRunning }, set: { _ in store.toggleGateway() }))
                    .labelsHidden().tint(.green).accessibilityLabel("启动或停止网关")
            }
            if let error = store.lastServerError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.footnote).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("gateway-state-error")
            }
            Rectangle().fill(.primary.opacity(0.08)).frame(height: 1)
            VStack(alignment: .leading, spacing: 7) {
                Label("本机 API 地址", systemImage: "network")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text(verbatim: "http://127.0.0.1:\(store.state.gateway.port)/v1")
                    .accessibilityIdentifier("gateway-local-url")
                    .font(.system(.body, design: .monospaced).weight(.medium))
                    .textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.7)
                Text("局域网客户端请将 127.0.0.1 替换为本机局域网地址。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Label("网关密钥", systemImage: "key.horizontal.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    Button { revealKey.toggle() } label: {
                        Image(systemName: revealKey ? "eye.slash" : "eye")
                    }.accessibilityLabel(revealKey ? "隐藏密钥" : "显示密钥")
                    Button {
                        UIPasteboard.general.string = store.gatewayKey
                        copied = true
                    } label: { Image(systemName: "doc.on.doc") }
                    .accessibilityLabel("复制网关密钥")
                }
                Group {
                    if revealKey {
                        Text(store.gatewayKey).textSelection(.enabled)
                    } else {
                        Text(String(repeating: "•", count: min(store.gatewayKey.count, 32)))
                    }
                }
                .font(.system(.footnote, design: .monospaced)).lineLimit(2).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.glassCard()
        .alert("已复制网关密钥", isPresented: $copied) {
            Button("好", role: .cancel) { }
        } message: {
            Text("请只粘贴到你信任的客户端；该密钥不会写入应用日志。")
        }
    }

    private var recentActivity: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "最近活动", subtitle: "来自网关运行时记录")
            if store.state.logLines.isEmpty {
                Text("暂无活动记录").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(Array(store.state.logLines.suffix(3).reversed().enumerated()), id: \.offset) { _, line in
                    Text(line).font(.footnote.monospaced()).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.glassCard()
    }
}
