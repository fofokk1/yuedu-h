import Foundation
import Testing
@testable import LegadoCore

private actor DetailPageCacheTransport: HTTPTransport {
    let base: String
    let pages: [String: String]
    let redirects: [String: String]
    private var urls: [String] = []

    init(base: String, pages: [String: String], redirects: [String: String] = [:]) {
        self.base = base
        self.pages = pages
        self.redirects = redirects
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        urls.append(url.absoluteString)
        let body = try #require(pages[url.path], "Unexpected request: \(url)")
        let finalURL = redirects[url.path].flatMap { URL(string: base + $0) } ?? url
        return .init(data: Data(body.utf8), statusCode: 200, headers: [:], finalURL: finalURL)
    }

    func requestedURLs() -> [String] { urls }
    func requestedPaths() -> [String] { urls.compactMap { URL(string: $0)?.path } }
}

/// Legado caches the search/detail page body transiently (`Book.infoHtml`,
/// `Book.tocHtml`, `SearchBook.infoHtml/tocHtml`) so a page that is also the
/// detail or TOC page is not requested twice. These tests pin those semantics.
struct DetailPageCacheTests {
    private let base = "https://detail-cache.example.test"

    private func source() -> BookSource {
        var source = BookSource(bookSourceUrl: base, bookSourceName: "详情缓存")
        source.searchUrl = "/search"
        source.ruleSearch = .init(bookList: "@CSS:li.result", name: "@CSS:a@text", bookUrl: "@CSS:a@href")
        var info = BookInfoRule()
        info.name = "@CSS:h1@text"
        info.author = "@CSS:.author@text"
        info.tocUrl = "@CSS:a.toc@href"
        // Android only lets the detail page rename the book when the source
        // opts in with a non-blank canReName marker.
        info.canReName = "1"
        source.ruleBookInfo = info
        var toc = TocRule()
        toc.chapterList = "@CSS:li.chapter"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        source.ruleToc = toc
        var content = ContentRule()
        content.content = "@CSS:div.content@text"
        source.ruleContent = content
        return source
    }

    @Test func searchResultOnTheSearchPageReusesItsBodyForDetail() async throws {
        let source = source()
        let page = """
            <h1>搜索页书名</h1><p class="author">搜索页作者</p>
            <ul><li class="result"><a href="/search">搜索页书名</a></li></ul>
            """
        let transport = DetailPageCacheTransport(base: base, pages: ["/search": page])
        let outcome = await BookSearchService(transport: transport).search(keyword: "书", page: 1, source: source)
        let found = try #require(outcome.books.first)
        #expect(found.bookURL == base + "/search")
        // Only a result whose URL is the search page itself keeps the body.
        #expect(found.infoHtml == page)
        #expect(found.tocHtml == nil)
        #expect(await transport.requestedURLs() == [base + "/search"])

        let detail = await NetworkBookService(transport: transport).loadDetail(searchBook: found, source: source)
        #expect(detail.book.name == "搜索页书名")
        #expect(detail.book.author == "搜索页作者")
        // The cached body is parsed without a second request and stays on the book.
        #expect(detail.book.infoHtml == page)
        #expect(detail.book.tocUrl == base + "/search")
        #expect(detail.book.tocHtml == page)
        #expect(detail.book.tocHtmlBaseURL == base + "/search")
        #expect(await transport.requestedURLs() == [base + "/search"])
    }

    @Test func searchResultWithOwnDetailURLDoesNotCacheTheSearchPage() async throws {
        let source = source()
        let page = """
            <h1>搜索页书名</h1>
            <ul><li class="result"><a href="/book/1">第一本</a></li></ul>
            """
        let transport = DetailPageCacheTransport(base: base, pages: [
            "/search": page,
            "/book/1": "<h1>详情书名</h1><p class='author'>详情作者</p>"
        ])
        let outcome = await BookSearchService(transport: transport).search(keyword: "书", page: 1, source: source)
        let found = try #require(outcome.books.first)
        #expect(found.bookURL == base + "/book/1")
        #expect(found.infoHtml == nil)
        #expect(found.tocHtml == nil)

        let detail = await NetworkBookService(transport: transport).loadDetail(searchBook: found, source: source)
        #expect(detail.book.name == "详情书名")
        #expect(await transport.requestedPaths() == ["/search", "/book/1"])
    }

    @Test func detailPageThatIsAlsoTheTOCPageIsReusedWithoutRequests() async throws {
        let source = source()
        let page = """
            <h1>同页书</h1>
            <ul><li class="chapter"><a href="/book/1">第一章</a></li></ul>
            <div class="content">同页正文</div>
            """
        let transport = DetailPageCacheTransport(base: base, pages: ["/book/1": page])
        let search = SearchBook(bookURL: base + "/book/1", origin: base, originName: "详情缓存", type: 0, name: "同页书")
        let service = NetworkBookService(transport: transport)

        let detail = await service.loadDetail(searchBook: search, source: source)
        #expect(detail.book.tocUrl == base + "/book/1")
        #expect(detail.book.tocHtml == page)
        #expect(detail.book.tocHtmlBaseURL == base + "/book/1")
        // A network detail parse never sets Book.infoHtml (Android only reads it).
        #expect(detail.book.infoHtml == nil)
        #expect(await transport.requestedPaths() == ["/book/1"])

        let toc = await service.loadChapters(book: detail.book, source: source)
        let chapter = try #require(toc.chapters.first)
        #expect(toc.chapters.map(\.title) == ["第一章"])
        #expect(chapter.url == base + "/book/1")
        #expect(await transport.requestedPaths() == ["/book/1"])

        // A chapter whose URL is the book page reuses the same body for content.
        let content = await service.loadContent(book: detail.book, chapter: chapter, source: source, maxPages: 1)
        #expect(content.content.contains("同页正文"))
        #expect(await transport.requestedPaths() == ["/book/1"])
    }

    @Test func redirectedDetailPageIsNotCachedAsTOCBody() async throws {
        let source = source()
        let page = "<h1>重定向书</h1><p class='author'>作者</p>"
        let transport = DetailPageCacheTransport(base: base, pages: ["/old": page], redirects: ["/old": "/new"])
        let search = SearchBook(bookURL: base + "/old", origin: base, originName: "详情缓存", type: 0, name: "重定向书")

        let detail = await NetworkBookService(transport: transport).loadDetail(searchBook: search, source: source)
        #expect(detail.book.name == "重定向书")
        // Android compares the TOC URL with the *original* book URL.
        #expect(detail.book.tocUrl == base + "/new")
        #expect(detail.book.tocHtml == nil)
        #expect(detail.book.tocHtmlBaseURL == nil)
    }

    @Test func oversizedDetailPageIsParsedButNotRetained() async throws {
        let source = source()
        let filler = String(repeating: "x", count: NetworkBookService.maximumCachedPageBytes + 1_024)
        let page = "<h1>大页面</h1><p class='author'>作者</p><!-- \(filler) -->"
        let transport = DetailPageCacheTransport(base: base, pages: ["/big": page])
        let search = SearchBook(bookURL: base + "/big", origin: base, originName: "详情缓存", type: 0, name: "大页面")

        let detail = await NetworkBookService(transport: transport).loadDetail(searchBook: search, source: source)
        #expect(detail.book.name == "大页面")
        #expect(detail.book.tocUrl == base + "/big")
        #expect(detail.book.tocHtml == nil)
        #expect(detail.book.tocHtmlBaseURL == nil)
    }

    @Test func detailFallbackSearchCarriesBothTransientBodies() async throws {
        var source = source()
        source.ruleSearch = nil
        source.bookUrlPattern = #"https://detail-cache\.example\.test/book/\d+"#
        let page = """
            <h1>回退书</h1><p class="author">作者</p>
            <ul><li class="chapter"><a href="/book/7">第一章</a></li></ul>
            """
        let transport = DetailPageCacheTransport(base: base, pages: ["/search": page], redirects: ["/search": "/book/7"])
        let outcome = await BookSearchService(transport: transport).search(keyword: "回退", page: 1, source: source)
        let found = try #require(outcome.books.first)
        #expect(found.bookURL == base + "/book/7")
        #expect(found.tocURL == base + "/book/7")
        #expect(found.infoHtml == page)
        // Book.toSearchBook() carries tocHtml as well.
        #expect(found.tocHtml == page)
        #expect(await transport.requestedPaths() == ["/search"])

        let service = NetworkBookService(transport: transport)
        let detail = await service.loadDetail(searchBook: found, source: source)
        #expect(detail.book.infoHtml == page)
        #expect(detail.book.tocHtml == page)
        #expect(detail.book.tocHtmlBaseURL == base + "/book/7")
        let toc = await service.loadChapters(book: detail.book, source: source)
        #expect(toc.chapters.map(\.title) == ["第一章"])
        #expect(await transport.requestedPaths() == ["/search"])
    }

    @Test func transientHTMLIsExcludedFromEncodingEqualityAndHash() throws {
        var book = Book(bookUrl: base + "/book", name: "甲", origin: "src")
        book.infoHtml = "<h1>甲</h1>"
        book.tocHtml = "<h1>甲</h1>"
        book.tocHtmlBaseURL = book.bookUrl
        let bookData = try JSONEncoder().encode(book)
        let bookJSON = String(decoding: bookData, as: UTF8.self)
        #expect(!bookJSON.contains("infoHtml"))
        #expect(!bookJSON.contains("tocHtml"))
        #expect(!bookJSON.contains("tocHtmlBaseURL"))
        let decoded = try JSONDecoder().decode(Book.self, from: bookData)
        #expect(decoded.infoHtml == nil)
        #expect(decoded.tocHtml == nil)
        #expect(decoded.tocHtmlBaseURL == nil)

        // Transient page bodies never take part in equality or hashing.
        var changed = decoded
        changed.infoHtml = "<h1>乙</h1>"
        changed.tocHtml = "不同的正文"
        changed.tocHtmlBaseURL = "https://elsewhere.example.test"
        #expect(changed == decoded)
        #expect(changed.hashValue == decoded.hashValue)
        #expect(Set<Book>([book, changed]).count == 1)

        // Persisted fields stay in value equality so shelf, detail and reader
        // models notice metadata and progress updates when they diff with ==.
        var renamed = decoded
        renamed.name = "乙"
        #expect(renamed != decoded)
        renamed = decoded
        renamed.durChapterIndex = 3
        #expect(renamed != decoded)

        var search = SearchBook(bookURL: base + "/book", origin: "src", originName: "源", type: 0, name: "甲")
        search.infoHtml = "<h1>甲</h1>"
        search.tocHtml = "<li>第一章</li>"
        let searchData = try JSONEncoder().encode(search)
        let searchJSON = String(decoding: searchData, as: UTF8.self)
        #expect(!searchJSON.contains("infoHtml"))
        #expect(!searchJSON.contains("tocHtml"))
        let decodedSearch = try JSONDecoder().decode(SearchBook.self, from: searchData)
        #expect(decodedSearch.infoHtml == nil)
        #expect(decodedSearch.tocHtml == nil)

        var other = decodedSearch
        other.infoHtml = "正文"
        other.tocHtml = "另一页"
        #expect(other == decodedSearch)
        #expect(other.hashValue == decodedSearch.hashValue)
        #expect(Set<SearchBook>([search, other]).count == 1)

        // Merged search metadata (origins, name, ...) must compare unequal so
        // SearchViewModel republishes updated rows.
        var merged = decodedSearch
        merged.origins = [decodedSearch.origin, "另一个源"]
        #expect(merged != decodedSearch)
        merged = decodedSearch
        merged.name = "丙"
        #expect(merged != decodedSearch)
    }
}
