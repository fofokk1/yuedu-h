import Foundation
import Testing
@testable import LegadoCore

struct ReadingGoalTests {
    @Test func clampsGoalMinutesToSupportedBounds() {
        #expect(ReadingGoal().dailyGoalMinutes == 120)
        #expect(ReadingGoal(dailyGoalMinutes: 0).dailyGoalMinutes == 1)
        #expect(ReadingGoal(dailyGoalMinutes: -30).dailyGoalMinutes == 1)
        #expect(ReadingGoal(dailyGoalMinutes: 1).dailyGoalMinutes == 1)
        #expect(ReadingGoal(dailyGoalMinutes: 1_440).dailyGoalMinutes == 1_440)
        #expect(ReadingGoal(dailyGoalMinutes: 1_441).dailyGoalMinutes == 1_440)
        #expect(ReadingGoal(dailyGoalMinutes: .max).dailyGoalMinutes == 1_440)
        #expect(ReadingGoal(dailyGoalMinutes: .min).dailyGoalMinutes == 1)
    }

    @Test func trimsProfileTextAndTreatsBlankAsAbsent() {
        let goal = ReadingGoal(userName: "  夜读人  ", avatar: " \n ", dailyGoalMinutes: 45)
        #expect(goal.userName == "夜读人")
        #expect(goal.avatar == nil)
        #expect(goal.dailyGoalMinutes == 45)

        let empty = ReadingGoal(userName: "", avatar: "https://example.org/avatar.png")
        #expect(empty.userName == nil)
        #expect(empty.avatar == "https://example.org/avatar.png")
    }

    @Test func decodingToleratesMissingAndMistypedFields() throws {
        let partial = try JSONDecoder().decode(ReadingGoal.self, from: Data(#"{"dailyGoalMinutes":45}"#.utf8))
        #expect(partial.dailyGoalMinutes == 45)
        #expect(partial.userName == nil)
        #expect(partial.avatar == nil)

        let mistyped = try JSONDecoder().decode(
            ReadingGoal.self,
            from: Data(#"{"userName":7,"avatar":[],"dailyGoalMinutes":"60"}"#.utf8)
        )
        #expect(mistyped == ReadingGoal())
        #expect(mistyped.dailyGoalMinutes == 120)

        let outOfRange = try JSONDecoder().decode(ReadingGoal.self, from: Data(#"{"dailyGoalMinutes":9999}"#.utf8))
        #expect(outOfRange.dailyGoalMinutes == 1_440)

        let blank = try JSONDecoder().decode(ReadingGoal.self, from: Data(#"{"userName":"  ","avatar":"  "}"#.utf8))
        #expect(blank.userName == nil)
        #expect(blank.avatar == nil)

        let emptyObject = try JSONDecoder().decode(ReadingGoal.self, from: Data("{}".utf8))
        #expect(emptyObject == ReadingGoal())
    }

    @Test func storeRoundTripsAndFallsBackToDefaults() throws {
        let suite = "ReadingGoalStoreTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(ReadingGoalStore.load(from: defaults) == ReadingGoal())

        defaults.set(Data("not json".utf8), forKey: ReadingGoalStore.defaultsKey)
        #expect(ReadingGoalStore.load(from: defaults) == ReadingGoal())

        let goal = ReadingGoal(userName: "夜读人", avatar: "https://example.org/a.png", dailyGoalMinutes: 90)
        #expect(ReadingGoalStore.save(goal, to: defaults))
        #expect(ReadingGoalStore.load(from: defaults) == goal)

        let updated = ReadingGoal(userName: nil, avatar: nil, dailyGoalMinutes: 1_440)
        #expect(ReadingGoalStore.save(updated, to: defaults))
        #expect(ReadingGoalStore.load(from: defaults) == updated)
    }

    @Test func rankAggregatesAcrossDevicesAndOrdersTiesByName() {
        let service = ReadingActivityService()
        let records = [
            ReadRecord(deviceId: "a", bookName: "Delta", readTime: 299),
            ReadRecord(deviceId: "b", bookName: "Delta", readTime: 200),
            ReadRecord(deviceId: "a", bookName: "Beta", readTime: 500),
            ReadRecord(deviceId: "a", bookName: "Alpha", readTime: 499),
            ReadRecord(deviceId: "b", bookName: "  Alpha  ", readTime: 1),
            ReadRecord(deviceId: "a", bookName: "   ", readTime: 9_000),
            ReadRecord(deviceId: "a", bookName: "Negative", readTime: -1),
            ReadRecord(deviceId: "a", bookName: "Zero", readTime: 0)
        ]

        let ranked = service.rankItems(records)
        #expect(ranked.map(\.bookName) == ["Alpha", "Beta", "Delta"])
        #expect(ranked.map(\.readTime) == [500, 500, 499])
        #expect(ranked.map(\.id) == ["Alpha", "Beta", "Delta"])
        #expect(service.rankItems(records, limit: 2).map(\.bookName) == ["Alpha", "Beta"])
        #expect(service.rankItems(records, limit: 1).map(\.bookName) == ["Alpha"])
        #expect(service.rankItems(records, limit: 50).count == 3)
        #expect(service.rankItems(records, limit: 0).isEmpty)
        #expect(service.rankItems(records, limit: -1).isEmpty)
        #expect(service.rankItems([]).isEmpty)
    }

    @Test func rankSaturatesOnOverflowInsteadOfTrapping() {
        let service = ReadingActivityService()
        let ranked = service.rankItems([
            ReadRecord(deviceId: "a", bookName: "大书", readTime: .max),
            ReadRecord(deviceId: "b", bookName: "大书", readTime: 10)
        ])
        #expect(ranked == [ReadingRankItem(bookName: "大书", readTime: .max)])
    }

    @Test func goalProgressUsesTodayOnlyAndClampsPercent() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 20)))
        let service = ReadingActivityService()
        let record = ReadRecord(
            deviceId: "a", bookName: "书", readTime: 120 * 60_000,
            dailyReadTimes: ["2026-12-29": Int64(30 * 60_000), "2026-12-28": Int64(90 * 60_000)]
        )
        let progress = service.goalProgress(
            [record], goal: ReadingGoal(dailyGoalMinutes: 60), now: now, calendar: calendar
        )
        #expect(progress.dailyGoalMinutes == 60)
        #expect(progress.todayReadTime == 30 * 60_000)
        #expect(progress.targetReadTime == 60 * 60_000)
        #expect(progress.fraction == 0.5)
        #expect(progress.percent == 50)
        #expect(progress.isAchieved == false)
        #expect(progress.remainingReadTime == 30 * 60_000)
    }

    @Test func goalProgressReportsCompletionBeyondGoal() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 23)))
        let service = ReadingActivityService()
        let exceeded = service.goalProgress(
            [ReadRecord(deviceId: "a", bookName: "书", dailyReadTimes: ["2026-12-29": Int64(90 * 60_000)])],
            goal: ReadingGoal(dailyGoalMinutes: 60), now: now, calendar: calendar
        )
        #expect(exceeded.fraction == 1.5)
        #expect(exceeded.percent == 100)
        #expect(exceeded.isAchieved)
        #expect(exceeded.remainingReadTime == 0)

        let almost = service.goalProgress(
            [ReadRecord(deviceId: "a", bookName: "书", dailyReadTimes: ["2026-12-29": Int64(60 * 60_000 - 1)])],
            goal: ReadingGoal(dailyGoalMinutes: 60), now: now, calendar: calendar
        )
        #expect(almost.percent == 99)
        #expect(almost.isAchieved == false)
        #expect(almost.remainingReadTime == 1)
    }

    @Test func goalProgressStartsFreshAtLocalMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let midnight = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 9)))
        let service = ReadingActivityService()
        let record = ReadRecord(
            deviceId: "a", bookName: "书",
            dailyReadTimes: ["2026-03-08": Int64(120 * 60_000), "2026-03-09": Int64(60_000)]
        )
        let before = service.goalProgress(
            [record], goal: ReadingGoal(dailyGoalMinutes: 30),
            now: midnight.addingTimeInterval(-1), calendar: calendar
        )
        #expect(before.todayReadTime == 120 * 60_000)
        #expect(before.isAchieved)

        let after = service.goalProgress(
            [record], goal: ReadingGoal(dailyGoalMinutes: 30), now: midnight, calendar: calendar
        )
        #expect(after.todayReadTime == 60_000)
        #expect(after.percent == 3)
        #expect(after.isAchieved == false)
    }

    @Test func goalProgressClampsConfiguredMinutes() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 12)))
        let progress = ReadingActivityService().goalProgress(
            [], goal: ReadingGoal(dailyGoalMinutes: 0), now: now, calendar: calendar
        )
        #expect(progress.dailyGoalMinutes == 1)
        #expect(progress.targetReadTime == 60_000)
        #expect(progress.percent == 0)
    }

    @Test func goalProgressClampsNegativeProgressInputs() {
        let progress = ReadingGoalProgress(dailyGoalMinutes: 60, todayReadTime: -5, targetReadTime: 0)
        #expect(progress.todayReadTime == 0)
        #expect(progress.fraction == 0)
        #expect(progress.percent == 0)
        #expect(progress.isAchieved == false)
        #expect(progress.remainingReadTime == 0)
    }
}
