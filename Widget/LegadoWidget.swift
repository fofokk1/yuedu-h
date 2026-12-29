import SwiftUI
import UIKit
import WidgetKit

private enum ReadingWidgetKind {
    static let goal = "com.yueduh.reader.widget.goal"
    static let rank = "com.yueduh.reader.widget.rank"
}

struct ReadingWidgetEntry: TimelineEntry, Sendable {
    let date: Date
    let snapshot: ReadingWidgetSnapshot
}

struct ReadingWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> ReadingWidgetEntry {
        ReadingWidgetEntry(date: Date(), snapshot: Self.placeholderSnapshot)
    }

    func getSnapshot(in context: Context, completion: @escaping (ReadingWidgetEntry) -> Void) {
        let snapshot = context.isPreview ? Self.placeholderSnapshot : ReadingWidgetSnapshot.load()
        completion(ReadingWidgetEntry(date: Date(), snapshot: snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ReadingWidgetEntry>) -> Void) {
        let now = Date()
        let entry = ReadingWidgetEntry(date: now, snapshot: ReadingWidgetSnapshot.load())
        completion(Timeline(entries: [entry], policy: .after(Self.nextRefresh(after: now))))
    }

    /// “今日已读”会在跨过午夜后归零，因此至少在次日零点后刷新一次时间线。
    private static func nextRefresh(after date: Date) -> Date {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date))
        return tomorrow?.addingTimeInterval(5 * 60) ?? date.addingTimeInterval(3_600)
    }

    private static let placeholderSnapshot = ReadingWidgetSnapshot(
        userName: "阅读者",
        dailyGoalMinutes: 120,
        todayReadTime: 48 * 60_000,
        totalReadTime: 36 * 3_600_000,
        bookCount: 3,
        currentStreak: 4,
        topBooks: [
            .init(bookName: "山海记", readTime: 12 * 3_600_000),
            .init(bookName: "潮声", readTime: 8 * 3_600_000),
            .init(bookName: "长夜行", readTime: 5 * 3_600_000)
        ],
        updatedAt: Date()
    )
}

struct ReadingGoalWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ReadingWidgetKind.goal, provider: ReadingWidgetProvider()) { entry in
            ReadingGoalWidgetView(entry: entry)
        }
        .configurationDisplayName("阅读目标")
        .description("查看今日阅读时长与每日目标进度。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct ReadingRankWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ReadingWidgetKind.rank, provider: ReadingWidgetProvider()) { entry in
            ReadingRankWidgetView(entry: entry)
        }
        .configurationDisplayName("阅读排行")
        .description("查看累计阅读时长排行前几名的书籍。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct LegadoWidgetBundle: WidgetBundle {
    var body: some Widget {
        ReadingGoalWidget()
        ReadingRankWidget()
    }
}

private struct ReadingGoalWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ReadingWidgetEntry

    private var snapshot: ReadingWidgetSnapshot { entry.snapshot }
    private var todayReadTime: Int64 { snapshot.todayReadTime(on: entry.date) }
    private var dailyGoalMinutes: Int { snapshot.dailyGoalMinutes }
    private var fraction: Double {
        let target = Int64(max(dailyGoalMinutes, 1)) * 60_000
        guard target > 0 else { return 0 }
        return min(max(Double(todayReadTime) / Double(target), 0), 1)
    }
    private var percent: Int { Int((fraction * 100).rounded(.down)) }

    var body: some View {
        Group {
            if family == .systemSmall {
                smallLayout
            } else {
                mediumLayout
            }
        }
        .readingWidgetBackground()
    }

    private var smallLayout: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("今日阅读", systemImage: "book.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(ReadingWidgetFormat.duration(todayReadTime))
                .font(.title3.weight(.bold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            ProgressView(value: fraction, total: 1)
                .tint(Color.accentColor)
            Text("目标 \(dailyGoalMinutes) 分钟 · \(percent)%")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(14)
    }

    private var mediumLayout: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text(snapshot.userName ?? "阅读者")
                    .font(.headline)
                    .lineLimit(1)
                Text("今日已读 \(ReadingWidgetFormat.duration(todayReadTime))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                ProgressView(value: fraction, total: 1)
                    .tint(Color.accentColor)
                Text("目标 \(dailyGoalMinutes) 分钟 · 连续 \(snapshot.currentStreak) 天")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Spacer(minLength: 0)
            Text("\(percent)%")
                .font(.title.weight(.bold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(16)
    }
}

private struct ReadingRankWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ReadingWidgetEntry

    private var books: [ReadingWidgetSnapshot.RankBook] {
        Array(entry.snapshot.topBooks.prefix(family == .systemSmall ? 3 : 5))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("阅读排行", systemImage: "trophy.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if books.isEmpty {
                emptyLayout
            } else {
                rankLayout
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
        .readingWidgetBackground()
    }

    private var emptyLayout: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("暂无排行")
                .font(.subheadline.weight(.semibold))
            Text("打开阅读H 开始阅读后，这里会显示累计阅读时长排行。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var rankLayout: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(books.indices, id: \.self) { index in
                let book = books[index]
                HStack(spacing: 8) {
                    Text("\(index + 1)")
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .frame(width: 18, height: 18)
                        .background(Color.accentColor.opacity(0.18), in: Circle())
                    Text(book.bookName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(ReadingWidgetFormat.duration(book.readTime))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private enum ReadingWidgetFormat {
    /// 将毫秒格式化为紧凑的阅读时长，如 “2时5分” 或 “45分”。
    static func duration(_ milliseconds: Int64) -> String {
        let totalMinutes = max(milliseconds, 0) / 60_000
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)时\(minutes)分" : "\(hours)时"
        }
        return "\(minutes)分"
    }
}

private extension View {
    /// iOS 17 起 Widget 需要通过 containerBackground 声明背景，旧系统继续使用 background。
    @ViewBuilder
    func readingWidgetBackground() -> some View {
        if #available(iOS 17.0, *) {
            containerBackground(for: .widget) { Color(uiColor: .systemBackground) }
        } else {
            background(Color(uiColor: .systemBackground))
        }
    }
}
