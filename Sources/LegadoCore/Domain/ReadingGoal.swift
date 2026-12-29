import Foundation

/// 阅读目标配置，对齐 Android `ReadRecordGoalConfig`（用户名 / 头像 / 每日目标分钟数）。
public struct ReadingGoal: Codable, Hashable, Sendable {
    public static let defaultDailyGoalMinutes = 120
    public static let minimumDailyGoalMinutes = 1
    public static let maximumDailyGoalMinutes = 1_440

    public var userName: String?
    public var avatar: String?
    public var dailyGoalMinutes: Int

    public init(
        userName: String? = nil,
        avatar: String? = nil,
        dailyGoalMinutes: Int = ReadingGoal.defaultDailyGoalMinutes
    ) {
        self.userName = Self.normalizedText(userName)
        self.avatar = Self.normalizedText(avatar)
        self.dailyGoalMinutes = Self.clampedMinutes(dailyGoalMinutes)
    }

    public static func clampedMinutes(_ minutes: Int) -> Int {
        min(max(minutes, minimumDailyGoalMinutes), maximumDailyGoalMinutes)
    }

    /// Trims text and treats blank input as absent so importers and the editor agree.
    public static func normalizedText(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private enum CodingKeys: String, CodingKey {
        case userName, avatar, dailyGoalMinutes
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Imported or legacy preferences may be partial or have wrong types;
        // fall back to Android's defaults instead of throwing away the whole goal.
        userName = Self.normalizedText((try? values.decodeIfPresent(String.self, forKey: .userName)) ?? nil)
        avatar = Self.normalizedText((try? values.decodeIfPresent(String.self, forKey: .avatar)) ?? nil)
        let minutes = (try? values.decodeIfPresent(Int.self, forKey: .dailyGoalMinutes)) ?? nil
        dailyGoalMinutes = Self.clampedMinutes(minutes ?? Self.defaultDailyGoalMinutes)
    }
}

/// 今日阅读目标进度。时长均为毫秒。
public struct ReadingGoalProgress: Hashable, Sendable {
    public let dailyGoalMinutes: Int
    public let todayReadTime: Int64
    public let targetReadTime: Int64
    /// 未截断的完成比例：超过目标时可大于 1。
    public let fraction: Double
    /// 0...100 的整数百分比，对齐 Android 的进度条取值。
    public let percent: Int

    public init(dailyGoalMinutes: Int, todayReadTime: Int64, targetReadTime: Int64) {
        let minutes = ReadingGoal.clampedMinutes(dailyGoalMinutes)
        let today = max(todayReadTime, 0)
        let target = max(targetReadTime, 0)
        let fraction = target > 0 ? Double(today) / Double(target) : 0
        self.dailyGoalMinutes = minutes
        self.todayReadTime = today
        self.targetReadTime = target
        self.fraction = fraction
        self.percent = min(100, max(0, Int((min(1, fraction) * 100).rounded(.down))))
    }

    public var isAchieved: Bool { targetReadTime > 0 && todayReadTime >= targetReadTime }

    public var remainingReadTime: Int64 { max(0, targetReadTime - todayReadTime) }
}

/// 阅读排行榜条目：按书名聚合后的累计阅读时长。
public struct ReadingRankItem: Hashable, Identifiable, Sendable {
    public let bookName: String
    public let readTime: Int64

    public var id: String { bookName }

    public init(bookName: String, readTime: Int64) {
        self.bookName = bookName
        self.readTime = readTime
    }
}

/// 阅读目标持久化（Android 保存在 SharedPreferences 的 JSON 中）。
public enum ReadingGoalStore {
    public static let defaultsKey = "readGoalConfigV1"

    public static func load(from defaults: UserDefaults = .standard) -> ReadingGoal {
        guard let data = defaults.data(forKey: defaultsKey),
              let goal = try? JSONDecoder().decode(ReadingGoal.self, from: data) else {
            return ReadingGoal()
        }
        return goal
    }

    @discardableResult
    public static func save(_ goal: ReadingGoal, to defaults: UserDefaults = .standard) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(goal) else { return false }
        defaults.set(data, forKey: defaultsKey)
        return true
    }
}

extension ReadingActivityService {
    /// 按书名聚合累计阅读时长并降序排行；时长相同时按书名排序。
    public func rankItems(_ records: [ReadRecord], limit: Int? = nil) -> [ReadingRankItem] {
        if let limit, limit <= 0 { return [] }
        var totals: [String: Int64] = [:]
        for record in records {
            let name = ReadingGoal.normalizedText(record.bookName) ?? ""
            guard !name.isEmpty, record.readTime > 0 else { continue }
            let (sum, overflow) = totals[name, default: 0].addingReportingOverflow(record.readTime)
            totals[name] = overflow ? .max : sum
        }
        let sorted = totals.map { ReadingRankItem(bookName: $0.key, readTime: $0.value) }
            .sorted { lhs, rhs in
                if lhs.readTime != rhs.readTime { return lhs.readTime > rhs.readTime }
                let order = lhs.bookName.localizedStandardCompare(rhs.bookName)
                if order != .orderedSame { return order == .orderedAscending }
                return lhs.bookName < rhs.bookName
            }
        guard let limit else { return sorted }
        return Array(sorted.prefix(limit))
    }

    /// 今日目标进度；今日时长与统计页共用同一份每日汇总。
    public func goalProgress(
        _ records: [ReadRecord],
        goal: ReadingGoal,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ReadingGoalProgress {
        let today = calendar.startOfDay(for: now)
        let key = Self.dayKey(for: today, calendar: calendar)
        let todayReadTime = dailyTotals(records)[key, default: 0]
        let minutes = ReadingGoal.clampedMinutes(goal.dailyGoalMinutes)
        return ReadingGoalProgress(
            dailyGoalMinutes: minutes,
            todayReadTime: todayReadTime,
            targetReadTime: Int64(minutes) * 60_000
        )
    }
}
