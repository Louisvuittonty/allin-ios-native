import Foundation

struct HourlyUsageBucket: Identifiable, Equatable {
    let hour: Int
    var recordCount: Int = 0
    var failureCount: Int = 0
    var observedTokens: Int = 0
    var unobservedTokenRecords: Int = 0

    var id: Int { hour }
}

struct DailyUsageBucket: Identifiable, Equatable {
    let date: Date
    var recordCount: Int
    var observedTokens: Int
    var observedTokenRecords: Int

    var id: Date { date }
}

enum UsageAggregation {
    /// Only records carrying explicit upstream token accounting contribute to totals.
    static func observedTokenTotal(_ records: [UsageRecord]) -> Int {
        records.reduce(0) { total, record in
            guard record.tokenUsageObserved == true else { return total }
            return UsageRecord.saturatedAdd(total, record.safeTokenTotal)
        }
    }

    static func unobservedTokenRecordCount(_ records: [UsageRecord]) -> Int {
        records.reduce(0) { count, record in
            record.tokenUsageObserved == true ? count : saturatedIncrement(count)
        }
    }

    static func daily(_ records: [UsageRecord], calendar: Calendar = .current) -> [DailyUsageBucket] {
        let grouped = Dictionary(grouping: records) { calendar.startOfDay(for: $0.time) }
        return grouped.map { day, rows in
            DailyUsageBucket(date: day, recordCount: rows.count,
                observedTokens: observedTokenTotal(rows),
                observedTokenRecords: rows.filter { $0.tokenUsageObserved == true }.count)
        }.sorted { $0.date < $1.date }
    }

    /// Exclude days with no explicit upstream token accounting; plotting zero there
    /// would incorrectly equate unknown usage with a known zero.
    static func observedDailyTokens(_ records: [UsageRecord], calendar: Calendar = .current) -> [DailyUsageBucket] {
        daily(records, calendar: calendar).filter { $0.observedTokenRecords > 0 }
    }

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
