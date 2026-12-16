import SwiftUI
import Foundation

// Shared visual language: native materials first, with an opaque accessibility fallback.
struct GlassCard: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        let padded = content.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        Group {
            if #available(iOS 26.0, *), !reduceTransparency {
                padded.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            } else {
                padded.background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            }
        }
    }
}
extension View {
    func glassCard() -> some View { modifier(GlassCard()) }
}

struct AppBackdrop: View {
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(uiColor: .systemGroupedBackground)
                Circle().fill(Color.cyan.opacity(0.19)).frame(width: 290).blur(radius: 72)
                    .position(x: geo.size.width * 0.88, y: 100)
                Circle().fill(Color.indigo.opacity(0.13)).frame(width: 320).blur(radius: 84)
                    .position(x: geo.size.width * 0.06, y: geo.size.height * 0.72)
            }.ignoresSafeArea()
        }
    }
}

struct SectionHeading: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title3.weight(.bold))
            if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MetricTile: View {
    let title: String
    let value: String
    let symbol: String
    var tint: Color = .accentColor
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: symbol).font(.title3.weight(.semibold)).foregroundStyle(tint)
            Text(value).font(.title2.monospacedDigit().weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).glassCard()
    }
}

struct StatusPill: View {
    let title: String
    let active: Bool
    var body: some View {
        Label(title, systemImage: active ? "checkmark.circle.fill" : "pause.circle.fill")
            .font(.caption.weight(.semibold)).foregroundStyle(active ? .green : .secondary)
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(.thinMaterial, in: Capsule())
    }
}

struct EmptyState: View {
    let symbol: String
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(28).frame(maxWidth: .infinity).glassCard()
    }
}

struct EndpointPolicy {
    static func validate(_ raw: String) -> String? {
        guard let c = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased(),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else {
            return "请输入不含账号、查询参数或片段的有效 API Base URL。"
        }
        let loopback = ["localhost", "127.0.0.1", "::1"].contains(host)
        guard scheme == "https" || (scheme == "http" && loopback) else {
            return "默认要求 HTTPS；仅允许 localhost / 127.0.0.1 / ::1 使用 HTTP。"
        }
        return nil
    }
}

/// Prevents URLSession from following a redirect with a credential-bearing request.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

func formatCount(_ value: Int) -> String {
    value.formatted(.number.locale(Locale(identifier: "zh_CN")))
}
