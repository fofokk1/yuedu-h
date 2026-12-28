#if canImport(PDFKit)
import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import LegadoCore

private enum PDFTestFixture {
    /// Draws a small, valid multi-page PDF with CoreGraphics so the suite does
    /// not need to ship a binary fixture. PDFKit is only available on Apple
    /// platforms, so everything here is gated behind `canImport(PDFKit)`.
    static func writePDF(at url: URL, pages: Int) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 300)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for page in 0..<pages {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(red: 0.92, green: 0.94, blue: 0.98, alpha: 1))
            context.fill(mediaBox)
            context.setFillColor(CGColor(red: 0.15, green: 0.25, blue: 0.45, alpha: 1))
            context.fill(CGRect(x: 20, y: 20, width: 160, height: 60 + CGFloat(page % 5) * 20))
            context.endPDFPage()
        }
        context.closePDF()
    }
}

struct PDFBookTests {
    @Test func pdfImportsIntoPagedSegmentsAndRendersPages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfURL = dir.appendingPathComponent("星海蓝图.pdf")
        try PDFTestFixture.writePDF(at: pdfURL, pages: 11)

        #expect(LocalBookService.supports(pdfURL))
        #expect(LocalBookService.isPDF(pdfURL))
        #expect(!LocalBookService.isComicArchive(pdfURL))
        #expect(!LocalBookService.isEditionSource(pdfURL))
        #expect(IncomingURLRoute.classify(pdfURL) == .localBook)

        let service = LocalBookService.live()
        let report = try service.openFile(at: pdfURL)
        #expect(report.book.name == "星海蓝图")
        #expect(report.book.type == 2)
        #expect(report.book.canUpdate == false)
        #expect(report.book.readConfig?.useReplaceRule == false)
        #expect(report.book.readConfig?.imageStyle == "FULL")
        #expect(report.book.coverUrl?.hasPrefix("data:image/png;base64,") == true)
        #expect(report.book.wordCount == "11 页")
        #expect(report.book.totalChapterNum == 2)
        #expect(report.chapters.map(\.title) == ["分段1", "分段2"])
        #expect(report.chapters.map(\.wordCount) == ["10 页", "1 页"])
        #expect(report.chapters[0].url == PDFBook.chapterURL(index: 0))
        #expect(report.chapters.allSatisfy { $0.bookUrl == report.book.bookUrl })

        let listed = try service.loadChapters(book: report.book)
        #expect(listed.chapters.map(\.title) == ["分段1", "分段2"])

        let first = try service.loadContent(book: report.book, chapter: report.chapters[0])
        let tail = try service.loadContent(book: report.book, chapter: report.chapters[1])
        let parser = ChapterImageParser()
        let firstBlocks = parser.blocks(in: first.content, baseURL: nil, allowBareURLs: true)
        let tailBlocks = parser.blocks(in: tail.content, baseURL: nil, allowBareURLs: true)
        #expect(firstBlocks.count == 10)
        #expect(tailBlocks.count == 1)

        let addresses: [String] = firstBlocks.compactMap {
            if case .image(let address) = $0.content { return address }
            return nil
        }
        #expect(addresses.count == 10)
        #expect(addresses.first == PDFBook.imageAddress(forPage: 0))
        #expect(addresses.last == PDFBook.imageAddress(forPage: 9))

        // The second segment keeps counting from page 10 instead of restarting.
        let tailAddresses: [String] = tailBlocks.compactMap {
            if case .image(let address) = $0.content { return address }
            return nil
        }
        #expect(tailAddresses == [PDFBook.imageAddress(forPage: 10)])
        #expect(tailAddresses.compactMap(PDFBook.pageIndex(fromImageAddress:)) == [10])

        // Pages render to PNG through the shared store and the comic-style loader.
        let png = try await PDFBookImageStore.shared.imageData(forPage: 0, in: pdfURL)
        #expect(Array(png.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])

        let dummySource = BookSource(bookSourceUrl: "local", bookSourceName: "local")
        let loader = ChapterImageLoader()
        let loaded = try await loader.load(addresses[0], source: dummySource, book: report.book, chapter: report.chapters[0])
        #expect(Array(loaded.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
        let tailLoaded = try await loader.load(tailAddresses[0], source: dummySource, book: report.book, chapter: report.chapters[1])
        #expect(Array(tailLoaded.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
    }

    @Test func pdfImportCopiesIntoManagedDirectoryAndCoverLoads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = dir.appendingPathComponent("LocalBooks")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = dir.appendingPathComponent("三体.pdf")
        try PDFTestFixture.writePDF(at: source, pages: 3)

        let service = LocalBookService.live()
        let report = try service.importFile(at: source, into: library)
        let copied = URL(string: report.book.bookUrl)
        #expect(copied?.isFileURL == true)
        #expect(copied?.deletingLastPathComponent().standardizedFileURL.path == library.standardizedFileURL.path)
        #expect(copied?.pathExtension.lowercased() == "pdf")
        #expect(report.book.name == "三体")
        #expect(report.book.type == 2)
        #expect(report.chapters.count == 1)
        #expect(report.chapters[0].wordCount == "3 页")

        let cover = try service.loadCover(at: copied ?? source)
        #expect(Array((cover ?? Data()).prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
    }

    @Test func pdfImageAddressRoundTripsAndRejectsForeignAddresses() {
        let address = PDFBook.imageAddress(forPage: 42)
        #expect(address == "legado-pdf://page?index=42")
        #expect(PDFBook.pageIndex(fromImageAddress: address) == 42)
        #expect(PDFBook.pageIndex(fromImageAddress: PDFBook.imageAddress(forPage: 0)) == 0)
        #expect(PDFBook.chapterURL(index: 3) == "legado-pdf://chapter/3")

        #expect(PDFBook.pageIndex(fromImageAddress: "legado-archive://entry?path=01.png") == nil)
        #expect(PDFBook.pageIndex(fromImageAddress: "https://example.com/page?index=1") == nil)
        #expect(PDFBook.pageIndex(fromImageAddress: "legado-pdf://page?index=-1") == nil)
        #expect(PDFBook.pageIndex(fromImageAddress: "legado-pdf://page?index=abc") == nil)
        #expect(PDFBook.pageIndex(fromImageAddress: "legado-pdf://other?index=1") == nil)
        #expect(PDFBook.pageIndex(fromImageAddress: "legado-pdf://page") == nil)
        #expect(PDFBook.pageIndex(fromImageAddress: "") == nil)
    }

    @Test func removedPDFReportsMissingFileInsteadOfTextFallback() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfURL = dir.appendingPathComponent("临时文档.pdf")
        try PDFTestFixture.writePDF(at: pdfURL, pages: 2)
        let service = LocalBookService.live()
        let report = try service.openFile(at: pdfURL)
        try FileManager.default.removeItem(at: pdfURL)

        #expect(throws: LocalBookError.self) {
            _ = try service.openFile(at: pdfURL)
        }
        #expect(throws: LocalBookError.self) {
            _ = try service.loadChapters(book: report.book)
        }
        #expect(throws: LocalBookError.self) {
            _ = try service.loadContent(book: report.book, chapter: report.chapters[0])
        }
        await #expect(throws: LocalBookError.self) {
            _ = try await ChapterImageLoader().load(
                PDFBook.imageAddress(forPage: 0),
                source: BookSource(bookSourceUrl: "local", bookSourceName: "local"),
                book: report.book,
                chapter: report.chapters[0]
            )
        }
    }

    @Test func mobiAzwAndUmdAreRoutedAsLocalBooksWithoutEditionOrPDFMatching() {
        let dir = FileManager.default.temporaryDirectory
        for name in ["旧书.mobi", "旧书.azw", "旧书.umd"] {
            let url = dir.appendingPathComponent(name)
            #expect(LocalBookService.supports(url))
            #expect(!LocalBookService.isPDF(url))
            #expect(!LocalBookService.isEditionSource(url))
            #expect(IncomingURLRoute.classify(url) == .localBook)
        }
        let mobi = dir.appendingPathComponent("旧书.mobi")
        let azw = dir.appendingPathComponent("旧书.azw")
        let umd = dir.appendingPathComponent("旧书.umd")
        #expect(LocalBookService.isMOBI(mobi))
        #expect(LocalBookService.isMOBI(azw))
        #expect(LocalBookService.isUMD(umd))
        #expect(!LocalBookService.supports(dir.appendingPathComponent("旧书.azw3")))
    }
}
#endif
