import Foundation
import Testing
@testable import LegadoCore

private actor TitleImageChapterLoader: ChapterContentLoading {
    private(set) var calls = 0
    private let url: String

    init(url: String) { self.url = url }

    func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int
    ) async -> ChapterContentReport {
        calls += 1
        return .init(title: "\(chapter.title)（新）", content: "正文\(chapter.index)", titleImageURL: url)
    }
}

struct ChapterTitleImageTests {
    @Test func contentTitleRuleSplitsTrailingImageURLAndKeepsTheCurrentImageOtherwise() {
        let https = ChapterTitleRule.resolve("第一章 新标题https://example.test/title.jpg",
                                             currentTitle: "第一章", currentImageURL: "https://example.test/old.jpg")
        #expect(https.title == "第一章 新标题")
        #expect(https.imageURL == "https://example.test/title.jpg")

        let data = ChapterTitleRule.resolve("data:image/png;base64,AAAA", currentTitle: "第一章", currentImageURL: nil)
        #expect(data.title == "第一章")
        #expect(data.imageURL == "data:image/png;base64,AAAA")

        let renamed = ChapterTitleRule.resolve("改名后的标题", currentTitle: "第一章",
                                               currentImageURL: "https://example.test/old.jpg")
        #expect(renamed.title == "改名后的标题")
        #expect(renamed.imageURL == "https://example.test/old.jpg")

        let missing = ChapterTitleRule.resolve(nil, currentTitle: "第一章", currentImageURL: "https://example.test/old.jpg")
        #expect(missing.title == nil)
        #expect(missing.imageURL == "https://example.test/old.jpg")

        let blank = ChapterTitleRule.resolve("  \n ", currentTitle: "第一章", currentImageURL: "https://example.test/old.jpg")
        #expect(blank.title == nil)
        #expect(blank.imageURL == "https://example.test/old.jpg")
    }

    @Test func cachedTitleImageRoundTripsAndLegacyEntriesStillDecode() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        try await cache.save(.init(bookURL: "book", chapterURL: "c1", title: "第一章",
                                   titleImageURL: "https://img.test/title.jpg", content: "正文", sourceID: "source"))
        let stored = try await cache.load(bookURL: "book", chapterURL: "c1")
        #expect(stored?.titleImageURL == "https://img.test/title.jpg")
        #expect(stored?.title == "第一章")

        // Releases before the title image field keep the same on-disk schema.
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let file = try #require(files.first { $0.pathExtension == "json" })
        var payload = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        payload.removeValue(forKey: "titleImageURL")
        try JSONSerialization.data(withJSONObject: payload).write(to: file, options: .atomic)
        let legacy = try await ChapterContentCache(directory: directory).load(bookURL: "book", chapterURL: "c1")
        #expect(legacy?.titleImageURL == nil)
        #expect(legacy?.content == "正文")
        #expect(legacy?.title == "第一章")
    }

    @Test func offlineCopyAndRetainedEditionPagesKeepTheTitleImage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ChapterContentCache(directory: root.appendingPathComponent("cache"))
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let chapter = BookChapter(url: "c1", title: "第一章", bookUrl: book.bookUrl, index: 0)
        let copy = try #require(OfflineTextCopy(book: book, source: nil))
        try await cache.save(.init(bookURL: book.bookUrl, chapterURL: chapter.url, title: "第一章",
                                   titleImageURL: "https://img.test/title.jpg", content: "正文", sourceID: book.origin))
        let offline = await cache.offlineText(copy, chapter: chapter)
        #expect(offline.titleImageURL == "https://img.test/title.jpg")
        #expect(await cache.offlineEntry(copy, chapter: chapter)?.titleImageURL == "https://img.test/title.jpg")

        // An older cached page without a title image gains one when the edition page is written later.
        let files = OfflineEditionFiles(root: root.appendingPathComponent("editions"))
        try FileManager.default.createDirectory(at: files.folder(book.bookUrl), withIntermediateDirectories: true)
        try await cache.save(.init(bookURL: book.bookUrl, chapterURL: chapter.url, title: "第一章",
                                   content: "旧正文", savedAt: 2_000, sourceID: book.origin))
        let incoming = CachedChapterContent(bookURL: book.bookUrl, chapterURL: chapter.url, title: "第一章",
                                            titleImageURL: "https://img.test/title.jpg", content: "正文",
                                            savedAt: 1_000, sourceID: book.origin)
        let retained = try await cache.retainForOffline(incoming, in: files)
        #expect(retained.savedAt == 2_000)
        #expect(retained.content == "旧正文")
        #expect(retained.titleImageURL == "https://img.test/title.jpg")
        #expect(try files.content(book: book.bookUrl, chapter: chapter.url)?.titleImageURL == "https://img.test/title.jpg")
    }

    @Test func readerEditKeepsTheTitleImage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let chapter = BookChapter(url: "c1", title: "第一章", bookUrl: book.bookUrl, index: 0)
        try await cache.save(.init(bookURL: book.bookUrl, chapterURL: chapter.url, title: "第一章",
                                   titleImageURL: "https://img.test/title.jpg", content: "原文", sourceID: book.origin))
        let coordinator = ChapterContentCoordinator(cache: cache)
        try await coordinator.saveEditedContent(book: book, chapter: chapter, title: "改过的标题", content: "编辑后的正文")
        let edited = try await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url)
        #expect(edited?.editedByReader == true)
        #expect(edited?.title == "改过的标题")
        #expect(edited?.titleImageURL == "https://img.test/title.jpg")
    }

    @Test func coordinatorStoresAndRestoresTheTitleImageFromCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let source = BookSource(bookSourceUrl: "source", bookSourceName: "源")
        let chapter = BookChapter(url: "c1", title: "第一章", bookUrl: book.bookUrl, index: 0)
        let loader = TitleImageChapterLoader(url: "https://img.test/title.jpg")
        let coordinator = ChapterContentCoordinator(loader: loader, cache: cache)

        let first = await coordinator.load(book: book, chapter: chapter, source: source)
        #expect(!first.loadedFromCache)
        #expect(first.report.title == "第一章（新）")
        #expect(first.report.titleImageURL == "https://img.test/title.jpg")
        #expect(try await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url)?.titleImageURL == "https://img.test/title.jpg")

        let second = await coordinator.load(book: book, chapter: chapter, source: source)
        #expect(second.loadedFromCache)
        #expect(second.report.title == "第一章（新）")
        #expect(second.report.titleImageURL == "https://img.test/title.jpg")
        #expect(await loader.calls == 1)
    }
}