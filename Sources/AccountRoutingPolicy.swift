import Foundation

/// Safe local fallback for Android's account `usage`/`pace` strategies.
/// It only uses explicit local observations and in-flight reservations. Missing
/// provider allowance data is never treated as an exhausted or free quota.
enum AccountRoutingPolicy {
    static func order(
        accounts: [ProviderAccount],
        providerID: String,
        strategy: AccountRoutingStrategy,
        usage: [UsageRecord],
        activeLoad: [String: Int],
        now: Date = Date()
    ) -> [ProviderAccount] {
        guard strategy != .rotate else { return accounts }
        let cutoff = now.addingTimeInterval(-86_400)
        var observedTokens: [String: Int] = [:]
        var observedRecords: Set<String> = []
        for record in usage where
            record.providerID == providerID &&
            record.accountID != nil &&
            record.tokenUsageObserved == true &&
            record.time >= cutoff {
            let accountID = record.accountID!
            observedRecords.insert(accountID)
            observedTokens[accountID] = UsageRecord.saturatedAdd(
                observedTokens[accountID, default: 0], record.safeTokenTotal)
        }
        let indexed = accounts.enumerated()
        switch strategy {
        case .rotate:
            return accounts
        case .usage:
            return indexed.sorted { lhs, rhs in
                let leftKnown = observedRecords.contains(lhs.element.id)
                let rightKnown = observedRecords.contains(rhs.element.id)
                if leftKnown != rightKnown { return leftKnown }
                let left = observedTokens[lhs.element.id, default: 0]
                let right = observedTokens[rhs.element.id, default: 0]
                if leftKnown && left != right { return left < right }
                let leftLoad = activeLoad[lhs.element.id, default: 0]
                let rightLoad = activeLoad[rhs.element.id, default: 0]
                if leftLoad != rightLoad { return leftLoad < rightLoad }
                return lhs.offset < rhs.offset
            }.map(\.element)
        case .pace:
            return indexed.sorted { lhs, rhs in
                let leftLoad = activeLoad[lhs.element.id, default: 0]
                let rightLoad = activeLoad[rhs.element.id, default: 0]
                if leftLoad != rightLoad { return leftLoad < rightLoad }
                let leftKnown = observedRecords.contains(lhs.element.id)
                let rightKnown = observedRecords.contains(rhs.element.id)
                if leftKnown != rightKnown { return leftKnown }
                let left = observedTokens[lhs.element.id, default: 0]
                let right = observedTokens[rhs.element.id, default: 0]
                if leftKnown && left != right { return left < right }
                return lhs.offset < rhs.offset
            }.map(\.element)
        }
    }
}
