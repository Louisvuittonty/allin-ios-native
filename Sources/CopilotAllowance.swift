import Foundation
import CoreFoundation

enum CopilotAllowanceUnit: String, Equatable, Sendable {
    case percent, requests, credits
}

struct CopilotAllowanceWindow: Equatable, Sendable {
    let name: String
    let remainingPercent: Double
    let resetAt: String?
}

/// A sanitized, read-only point-in-time observation. Missing/unrecognized quota is nil, not zero.
struct CopilotAllowance: Equatable, Sendable {
    let observedAt: Date
    let unit: CopilotAllowanceUnit
    let remaining: Double?
    let windows: [CopilotAllowanceWindow]

    static func parse(_ root: [String: Any], observedAt: Date = Date()) -> CopilotAllowance? {
        guard observedAt.timeIntervalSince1970.isFinite else { return nil }
        if let snapshots = root["quota_snapshots"] as? [String: Any] {
            return parseSnapshots(snapshots, root: root, observedAt: observedAt)
        }
        return parseLegacy(root, observedAt: observedAt)
    }

    private static func parseSnapshots(_ snapshots: [String: Any], root: [String: Any],
                                       observedAt: Date) -> CopilotAllowance? {
        let names = ["premium_interactions", "chat", "completions"]
        var windows: [CopilotAllowanceWindow] = []
        var premiumRemaining: Double?
        var premiumUnit: CopilotAllowanceUnit = .requests

        for name in names {
            guard let item = snapshots[name] as? [String: Any] else { continue }
            let snapshotReset = resetValue(item["quota_reset_at"])
            let reset = snapshotReset ?? rootReset(root)
            let unlimited = bool(item["unlimited"]) == true
            let hasQuota = bool(item["has_quota"])

            if unlimited {
                if name == "premium_interactions", hasQuota == false {
                    windows.append(.init(name: name, remainingPercent: 0, resetAt: reset))
                }
                continue
            }

            let rawEntitlement = number(item["entitlement"])
            // A known zero entitlement means no allowance; skip both percent and balance.
            if rawEntitlement == 0 { continue }
            let entitlement = rawEntitlement.flatMap { $0 > 0 ? $0 : nil }
            let remaining = nonnegative(item["quota_remaining"]) ?? nonnegative(item["remaining"])
            if name == "premium_interactions", let remaining {
                premiumRemaining = remaining
                let snapshotBilling = bool(item["token_based_billing"])
                let usesCredits = snapshotBilling ?? bool(root["token_based_billing"]) ?? false
                premiumUnit = usesCredits ? .credits : .requests
            }

            let percentage: Double?
            if let entitlement, let remaining {
                percentage = min(100, max(0, remaining * 100 / entitlement))
            } else {
                percentage = boundedPercent(item["percent_remaining"])
            }
            if let percentage {
                windows.append(.init(name: name, remainingPercent: percentage, resetAt: reset))
            }
        }
        guard !windows.isEmpty || premiumRemaining != nil else { return nil }
        return .init(observedAt: observedAt,
                     unit: premiumRemaining == nil ? .percent : premiumUnit,
                     remaining: premiumRemaining, windows: windows)
    }

    private static func parseLegacy(_ root: [String: Any], observedAt: Date) -> CopilotAllowance? {
        guard let totals = root["monthly_quotas"] as? [String: Any],
              let remaining = root["limited_user_quotas"] as? [String: Any] else { return nil }
        let reset = rootReset(root)
        var windows: [CopilotAllowanceWindow] = []
        for name in ["chat", "completions"] {
            guard let total = number(totals[name]), total > 0,
                  let left = nonnegative(remaining[name]) else { continue }
            windows.append(.init(name: name, remainingPercent: min(100, max(0, left * 100 / total)), resetAt: reset))
        }
        guard !windows.isEmpty else { return nil }
        return .init(observedAt: observedAt, unit: .percent, remaining: nil, windows: windows)
    }

    private static func rootReset(_ root: [String: Any]) -> String? {
        for key in ["quota_reset_date_utc", "quota_reset_date", "limited_user_reset_date"] {
            if let value = resetValue(root[key]) { return value }
        }
        return nil
    }

    private static func resetValue(_ raw: Any?) -> String? {
        if let text = raw as? String {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.count <= 64,
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
            return value
        }
        if let value = number(raw), value > 0 { return String(value) }
        return nil
    }

    private static func boundedPercent(_ raw: Any?) -> Double? {
        guard let value = number(raw), (0...100).contains(value) else { return nil }
        return value
    }

    private static func nonnegative(_ raw: Any?) -> Double? {
        guard let value = number(raw), value >= 0 else { return nil }
        return value
    }

    private static func number(_ raw: Any?) -> Double? {
        if let text = raw as? String {
            guard !text.isEmpty, let value = Double(text), value.isFinite else { return nil }
            return value
        }
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let result = value.doubleValue
        return result.isFinite ? result : nil
    }

    private static func bool(_ raw: Any?) -> Bool? {
        if let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() {
            return value.boolValue
        }
        if let text = raw as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        }
        return nil
    }
}
