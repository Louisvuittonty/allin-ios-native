import Foundation
import Combine

/// In-memory login transaction. Device codes and acquired OAuth tokens are never published or logged.
@MainActor
final class CopilotLoginModel: ObservableObject {
    enum Phase: Equatable { case idle, requesting, waiting, checking, retryCheck, ready, failed, cancelled }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var userCode = ""
    @Published private(set) var verificationURL: URL?
    @Published private(set) var message = ""
    @Published private(set) var identity: CopilotIdentity?
    private let api: CopilotAPI
    private let now: () -> Date
    private let sleep: (TimeInterval) async throws -> Void
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var pendingToken: String?
    private var readyCredential: CopilotCredential?

    init(api: CopilotAPI = CopilotAPI(), now: @escaping () -> Date = Date.init,
         sleep: @escaping (TimeInterval) async throws -> Void = { seconds in
             try await Task.sleep(nanoseconds: UInt64(max(0, min(1800, seconds)) * 1_000_000_000))
         }) {
        self.api = api; self.now = now; self.sleep = sleep
    }
    deinit { task?.cancel() }

    func start() {
        cancel()
        let id = UUID(); generation = id; phase = .requesting; message = "正在申请设备授权码…"
        task = Task { [weak self] in await self?.authorize(id: id) }
    }
    func cancel() {
        generation = UUID(); task?.cancel(); task = nil
        pendingToken = nil; readyCredential = nil; identity = nil
        userCode = ""; verificationURL = nil; phase = .cancelled; message = "授权已取消。"
    }
    func credentialForCommit() -> CopilotCredential? { phase == .ready ? readyCredential : nil }
    func retryCheck() {
        guard phase == .retryCheck, pendingToken != nil else { return }
        let id = generation; phase = .checking
        task = Task { [weak self] in await self?.check(id: id) }
    }
    private func active(_ id: UUID) -> Bool { generation == id && !Task.isCancelled }

    private func authorize(id: UUID) async {
        do {
            let flow = try await api.startDevice(now: now())
            guard active(id) else { return }
            userCode = flow.userCode; verificationURL = flow.verificationURL
            phase = .waiting; message = "请在 GitHub 浏览器页面输入设备码并确认授权。"
            var interval = flow.interval
            var next = now().addingTimeInterval(interval)
            while active(id) {
                guard now() < flow.expiresAt else { throw CopilotAuthError.expired }
                try await sleep(max(0, min(next, flow.expiresAt).timeIntervalSince(now())))
                guard active(id) else { return }
                guard now() < flow.expiresAt else { throw CopilotAuthError.expired }
                let result: CopilotOAuthPoll
                do { result = try await api.poll(deviceCode: flow.deviceCode) }
                catch {
                    if error is CancellationError { throw error }
                    guard active(id) else { return }
                    if let auth = error as? CopilotAuthError, auth == .invalidCredential || auth == .denied { throw auth }
                    interval = min(120, interval + 5)
                    next = now().addingTimeInterval(interval)
                    message = "授权服务暂不可用，按退避间隔等待；可随时取消。"
                    continue
                }
                guard active(id) else { return }
                switch result {
                case .pending: break
                case .slowDown:
                    interval += 5
                    message = "GitHub 要求放慢轮询，已延长间隔。"
                case .denied: throw CopilotAuthError.denied
                case .expired: throw CopilotAuthError.expired
                case .authorized(let token):
                    // Authorization has completed: never return to polling after this boundary.
                    pendingToken = token; userCode = ""; verificationURL = nil
                    await check(id: id)
                    return
                }
                next = now().addingTimeInterval(interval)
            }
        } catch {
            guard active(id) else { return }
            pendingToken = nil; readyCredential = nil; userCode = ""; verificationURL = nil
            phase = .failed
            message = (error as? CopilotAuthError ?? .unavailable).localizedDescription
        }
    }

    private func check(id: UUID) async {
        guard let token = pendingToken, active(id) else { return }
        phase = .checking; message = "正在核验 GitHub 身份和 Copilot 访问权限…"
        do {
            let identity = try await api.identity(githubToken: token)
            _ = try await api.exchange(githubToken: token, now: now())
            guard active(id) else { return }
            let credential = CopilotCredential(githubToken: token, identity: identity)
            guard credential.isValid else { throw CopilotAuthError.invalidCredential }
            readyCredential = credential; pendingToken = nil; self.identity = identity
            phase = .ready; message = "授权检查通过。确认保存后才会写入钥匙串；没有发送模型请求。"
        } catch {
            guard active(id) else { return }
            readyCredential = nil; phase = .retryCheck
            message = (error as? CopilotAuthError ?? .unavailable).localizedDescription + " 可重试权限检查，不会重新轮询已完成的授权。"
        }
    }
}
