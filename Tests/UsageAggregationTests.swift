import XCTest
@testable import AllInIOS

final class UsageAggregationTests: XCTestCase {
    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func row(_ timestamp: String, status: Int = 200, input: Int = 0, output: Int = 0,
                     observed: Bool? = true, attempt: Int? = nil) -> UsageRecord {
        let formatter = ISO8601DateFormatter()
        let date = formatter.date(from: timestamp)!
        return UsageRecord(time: date, model: "m", provider: "P", statusCode: status,
                           inputTokens: input, outputTokens: output, attemptNumber: attempt,
                           tokenUsageObserved: observed)
    }

    func testEmptyInputProducesAllTwentyFourZeroBuckets() {
        let buckets = UsageAggregation.hourly([], calendar: utcCalendar)
        XCTAssertEqual(buckets.count, 24)
        XCTAssertEqual(buckets.map(\.hour), Array(0..<24))
        XCTAssertTrue(buckets.allSatisfy { $0.recordCount == 0 && $0.failureCount == 0 &&
            $0.observedTokens == 0 && $0.unobservedTokenRecords == 0 })
    }

    func testLocalMidnightAndTwentyThreeHourBucketsAndUnobservedTokens() {
        let rows = [
            row("2026-12-17T00:05:00Z", input: 10, output: 5),
            row("2026-12-17T00:45:00Z", status: 429, observed: false, attempt: 1),
            row("2026-12-17T23:59:00Z", input: 0, output: 0),
            row("2026-12-18T00:00:00Z", status: 502, observed: nil)
        ]
        let buckets = UsageAggregation.hourly(rows, calendar: utcCalendar)
        XCTAssertEqual(buckets[0].recordCount, 3)
        XCTAssertEqual(buckets[0].failureCount, 2)
        XCTAssertEqual(buckets[0].observedTokens, 15, "Unknown token usage must not be added as zero")
        XCTAssertEqual(buckets[0].unobservedTokenRecords, 2)
        XCTAssertEqual(buckets[23].recordCount, 1)
        XCTAssertEqual(buckets[23].observedTokens, 0, "Observed zero is distinct from unknown")
        XCTAssertEqual(buckets[23].unobservedTokenRecords, 0)
        XCTAssertEqual(buckets[1].recordCount, 0)
    }

    func testUsesInjectedLocalTimeZoneAndCountsAttemptsAsRecords() {
        var pacific = utcCalendar
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let record = row("2026-12-17T00:30:00Z", status: 401, observed: false, attempt: 2)
        let buckets = UsageAggregation.hourly([record], calendar: pacific)
        XCTAssertEqual(buckets[16].recordCount, 1, "00:30 UTC is 16:30 on the preceding Pacific day in winter")
        XCTAssertEqual(buckets[16].failureCount, 1)
        XCTAssertEqual(buckets[16].unobservedTokenRecords, 1)
    }

    func testObservedTotalsExcludeUnknownTokenRecordsAndKeepKnownZeroDistinct() {
        let rows = [
            row("2026-12-17T00:05:00Z", input: 10, output: 5, observed: true),
            row("2026-12-17T00:45:00Z", input: 900, output: 100, observed: false),
            row("2026-12-17T01:00:00Z", input: 40, output: 10, observed: nil),
            row("2026-12-17T02:00:00Z", input: 0, output: 0, observed: true)
        ]
        XCTAssertEqual(UsageAggregation.observedTokenTotal(rows), 15,
                       "Values on records without explicit usage observation are not reported as billable totals")
        XCTAssertEqual(UsageAggregation.unobservedTokenRecordCount(rows), 2)
        XCTAssertEqual(UsageAggregation.observedTokenTotal([rows[3]]), 0,
                       "An explicitly observed zero is different from unknown usage")
        XCTAssertEqual(UsageAggregation.unobservedTokenRecordCount([rows[3]]), 0)
    }

    func testDailyTokenSeriesOmitsUnknownOnlyDaysButPreservesReportedZero() {
        let rows = [
            row("2026-12-17T12:00:00Z", input: 800, output: 200, observed: false),
            row("2026-12-18T09:00:00Z", input: 0, output: 0, observed: true),
            row("2026-12-19T09:00:00Z", input: 10, output: 5, observed: true)
        ]
        let daily = UsageAggregation.daily(rows, calendar: utcCalendar)
        XCTAssertEqual(daily.count, 3)
        XCTAssertEqual(daily[0].recordCount, 1)
        XCTAssertEqual(daily[0].observedTokenRecords, 0)
        XCTAssertEqual(daily[0].observedTokens, 0)

        let chart = UsageAggregation.observedDailyTokens(rows, calendar: utcCalendar)
        XCTAssertEqual(chart.count, 2, "A day with unknown usage must not create a fake zero point")
        XCTAssertEqual(chart.map(\.observedTokens), [0, 15], "Explicitly reported zero remains chartable")
    }

    func testObservedTokenSumsSaturateAtIntMax() {
        let rows = [
            UsageRecord(time: Date(timeIntervalSince1970: 0), model: "m", provider: "P", statusCode: 200,
                        inputTokens: Int.max - 1, outputTokens: 10, tokenUsageObserved: true),
            UsageRecord(time: Date(timeIntervalSince1970: 1800), model: "m", provider: "P", statusCode: 200,
                        inputTokens: Int.max, outputTokens: 0, tokenUsageObserved: true)
        ]
        XCTAssertEqual(UsageAggregation.hourly(rows, calendar: utcCalendar)[0].observedTokens, Int.max)
    }
}
