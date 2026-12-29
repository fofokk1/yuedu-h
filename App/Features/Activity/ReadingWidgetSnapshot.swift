import Foundation
#if os(iOS) && canImport(WidgetKit)
import WidgetKit
#endif

/// 主 App 与 Widget 共享的最小只读数据快照。
/// 只依赖 Foundation，便于同时编入 App 和 Widget 扩展。
struct ReadingWidgetSnapshot: Codable, Equatable, Sendable {
    struct RankBook: Codable, Equatable, Sendable {
        let bookName: String
        let readTime: Int64

        init(bookName: String, readTime: Int64) {
            self.bookName = bookName
            self.readTime = max(readTime, 0)
        }
    }

    static let appGroupIdentifier = "group.com.yueduh.reader"
    static let defaultsKey = "readingWidgetSnapshotV1"

    var userName: String?
    var avatar: String?
    var dailyGoalMinutes: Int
    var todayReadTime: Int64
    var totalReadTime: Int64
    var bookCount: Int
    var currentStreak: Int
    var topBooks: [RankBook]
    var updatedAt: Date

    init(
        userName: String? = nil,
        avatar: String? = nil,
        dailyGoalMinutes: Int = 120,
        todayReadTime: Int64 = 0,
        totalReadTime: Int64 = 0,
        bookCount: Int = 0,
        currentStreak: Int = 0,
        topBooks: [RankBook] = [],
        updatedAt: Date = .distantPast
    ) {
        let trimmedName = userName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAvatar = avatar?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.userName = trimmedName?.isEmpty == true ? nil : trimmedName
        self.avatar = trimmedAvatar?.isEmpty == true ? nil : trimmedAvatar
        self.dailyGoalMinutes = min(max(dailyGoalMinutes, 1), 1_440)
        self.todayReadTime = max(todayReadTime, 0)
        self.totalReadTime = max(totalReadTime, 0)
        self.bookCount = max(bookCount, 0)
        self.currentStreak = max(currentStreak, 0)
        self.topBooks = Array(topBooks.filter { !$0.bookName.isEmpty && $0.readTime > 0 }.prefix(5))
        self.updatedAt = updatedAt
    }

    static var empty: ReadingWidgetSnapshot { ReadingWidgetSnapshot() }

    /// 跨过午夜后，旧快照中的“今日”时长不应继续沿用。
    func todayReadTime(on date: Date = Date(), calendar: Calendar = .current) -> Int64 {
        calendar.isDate(updatedAt, inSameDayAs: date) ? todayReadTime : 0
    }

    static func load(from defaults: UserDefaults? = nil) -> ReadingWidgetSnapshot {
        let store = defaults ?? sharedDefaults
        guard let data = store.data(forKey: defaultsKey),
              let snapshot = try? JSONDecoder().decode(ReadingWidgetSnapshot.self, from: data) else {
            return .empty
        }
        return snapshot
    }

    @discardableResult
    static func save(_ snapshot: ReadingWidgetSnapshot, to defaults: UserDefaults? = nil) -> Bool {
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        (defaults ?? sharedDefaults).set(data, forKey: defaultsKey)
        return true
    }

    static func reloadWidgets() {
        #if os(iOS) && canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: appGroupIdentifier) ?? .standard
    }
}
