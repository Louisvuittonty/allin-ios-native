import Foundation

struct HourlyUsageBucket: Identifiable, Equatable {
    let hour: Int
    var recordCount: Int = 0
    var failureCount: Int = 0
    var observedTokens: Int = 0
    var unobservedTokenRecords: Int = 0

    var id: Int { hour }
}

enum UsageAggregation {
    /// Group retained local records by the user's local hour. These are records/attempts,
    /// not deduplicated requests or provider-billed usage.
    static func hourly(_ records: [UsageRecord], calendar: Calendar = .current) -> [HourlyUsageBucket] {
        var buckets = (0..<24).map { HourlyUsageBucket(hour: $0) }
        for record in records {
            let hour = calendar.component(.hour, from: record.time)
            guard (0..<24).contains(hour) else { continue }
            buckets[hour].recordCount = saturatedIncrement(buckets[hour].recordCount)
            if record.statusCode >= 400 {
                buckets[hour].failureCount = saturatedIncrement(buckets[hour].failureCount)
            }
            if record.tokenUsageObserved == true {
                buckets[hour].observedTokens = UsageRecord.saturatedAdd(
                    buckets[hour].observedTokens, record.safeTokenTotal)
            } else {
                buckets[hour].unobservedTokenRecords = saturatedIncrement(buckets[hour].unobservedTokenRecords)
            }
        }
        return buckets
    }

    private static func saturatedIncrement(_ value: Int) -> Int {
        value == Int.max ? Int.max : max(0, value) + 1
    }
}
