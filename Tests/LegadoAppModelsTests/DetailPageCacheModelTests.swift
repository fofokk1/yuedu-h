import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

private actor ModelDetailCacheTransport: HTTPTransport {
    let pages: [String: String]
    private var paths: [String] = []

    init(pages: [String: String]) {
        self.pages = pages
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        paths.append(url.path)
        let body = try #require(pages[url.path], "Unexpected request: \(url)")
        return .init(data: Data(body.utf8), statusCode: 200, headers: [:], finalURL: url)
    }

    func requestedPaths() -> [String] { paths }
}

@MainActor
struct DetailPageCacheModelTests {
    @Test func addingBookToShelfStripsTransientPageBodies() async {
        let repository = InMemoryBookRepository()
        let model = BookLibraryModel(repository: repository, chapterRepository: InMemoryBookChapterRepository())
        var book = Book(bookUrl: "https://cache.test/book", name: "缓存书", origin: "https://cache.test")
        book.infoHtml = "<h1>缓存书</h1>"
        book.tocHtml = "<li>第一章</li>"
        book.tocHtmlBaseURL = book.bookUrl

        #expect(await model.addOrUpdate(book))

        let shelf = model.books.first(where: { $0.bookUrl == book.bookUrl })
        #expect(shelf?.name == "缓存书")
        #expect(shelf?.infoHtml == nil)
        #expect(shelf?.tocHtml == nil)
        #expect(shelf?.tocHtmlBaseURL == nil)
        let stored = await repository.load()
        #expect(stored.count == 1)
        #expect(stored.first?.infoHtml == nil)
        #expect(stored.first?.tocHtml == nil)
        #expect(stored.first?.tocHtmlBaseURL == nil)

        // Transient bodies are also dropped from progress-only writes.
        var progress = book
        progress.durChapterIndex = 3
        progress.durChapterTitle = "第四章"
        progress.durChapterPos = 12
        let chapter = BookChapter(url: "chapter-4", title: "第四章", bookUrl: book.bookUrl, index: 3)
        await model.updateProgress(for: progress, chapter: chapter, position: 12)

        let updated = model.books.first(where: { $0.bookUrl == book.bookUrl })
        #expect(updated?.durChapterIndex == 3)
        #expect(updated?.durChapterTitle == "第四章")
        #expect(updated?.durChapterPos == 12)
        #expect(updated?.infoHtml == nil)
        #expect(updated?.tocHtml == nil)
        #expect(updated?.tocHtmlBaseURL == nil)
        let afterProgress = await repository.load()
        #expect(afterProgress.first?.durChapterIndex == 3)
        #expect(afterProgress.first?.infoHtml == nil)
        #expect(afterProgress.first?.tocHtml == nil)
        #expect(afterProgress.first?.tocHtmlBaseURL == nil)
    }

    @Test func detailViewCopiesTransientBodiesIntoTheWorkingBook() async {
        let base = "https://model-cache.example.test"
        var source = BookSource(bookSourceUrl: base, bookSourceName: "缓存源")
        var info = BookInfoRule()
        info.name = "@CSS:h1@text"
        info.tocUrl = "@CSS:a.toc@href"
        source.ruleBookInfo = info
        var toc = TocRule()
        toc.chapterList = "@CSS:li.chapter"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        source.ruleToc = toc
        var content = ContentRule()
        content.content = "@CSS:div.content@text"
        source.ruleContent = content

        let page = """
            <h1>同页书</h1>
            <ul><li class="chapter"><a href="/book/9">第一章</a></li></ul>
            <div class="content">同页正文</div>
            """
        let transport = ModelDetailCacheTransport(pages: ["/book/9": page])
        let search = SearchBook(bookURL: base + "/book/9", origin: base, originName: "缓存源", type: 0, name: "同页书")
        let model = BookDetailViewModel(searchBook: search, source: source,
                                        service: NetworkBookService(transport: transport),
                                        chapterRepository: InMemoryBookChapterRepository())
        await model.load(persistDirectory: false)

        #expect(model.state == .ready)
        #expect(model.book.tocUrl == search.bookURL)
        #expect(model.book.tocHtml == page)
        #expect(model.book.tocHtmlBaseURL == search.bookURL)
        #expect(model.book.infoHtml == nil)
        #expect(model.chapters.map(\.title) == ["第一章"])
        #expect(await transport.requestedPaths() == ["/book/9"])
    }
}
