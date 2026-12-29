import Foundation
import Testing
@testable import LegadoCore

struct BookChapterRepositoryTests {
    @Test func normalizesAndPersistsChaptersPerBook() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = FileBookChapterRepository(directory: directory)
        var chapter = BookChapter(url: "1", title: "第一章", bookUrl: "wrong", index: 9)
        chapter.wordCount = "1000"

        try await repository.save([chapter], bookURL: "book-a")
        let restored = try await repository.load(bookURL: "book-a")

        #expect(restored.first?.bookUrl == "book-a")
        #expect(restored.first?.index == 0)
        #expect(restored.first?.wordCount == "1000")
        #expect(try await repository.load(bookURL: "book-b").isEmpty)
    }

    @Test func removesOnlyRequestedBook() async throws {
        let repository = InMemoryBookChapterRepository()
        let a = BookChapter(url: "1", title: "A", bookUrl: "a", index: 0)
        let b = BookChapter(url: "1", title: "B", bookUrl: "b", index: 0)
        await repository.save([a], bookURL: "a")
        await repository.save([b], bookURL: "b")

        await repository.remove(bookURL: "a")

        #expect(await repository.load(bookURL: "a").isEmpty)
        #expect(await repository.load(bookURL: "b") == [b])
    }
    @Test func updatesOneChapterMetadataWithoutReplacingTheDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = FileBookChapterRepository(directory: directory)
        let chapters = (0..<3).map { BookChapter(url: "u\($0)", title: "原\($0)", bookUrl: "book", index: $0) }
        try await repository.save(chapters, bookURL: "book")

        try await repository.updateChapterMetadata(bookURL: "book", chapterURL: "u1", title: "改1",
                                                    imageURL: "https://img.test/1.jpg")
        var stored = try await repository.load(bookURL: "book")
        #expect(stored.map(\.title) == ["原0", "改1", "原2"])
        #expect(stored[1].imageURL == "https://img.test/1.jpg")
        #expect(stored[0].imageURL == nil)

        // A missing image keeps the directory image, and unknown chapters are ignored.
        try await repository.updateChapterMetadata(bookURL: "book", chapterURL: "u1", title: "再改1", imageURL: nil)
        try await repository.updateChapterMetadata(bookURL: "book", chapterURL: "missing", title: "不存在", imageURL: nil)
        stored = try await repository.load(bookURL: "book")
        #expect(stored.map(\.title) == ["原0", "再改1", "原2"])
        #expect(stored[1].imageURL == "https://img.test/1.jpg")
        #expect(stored.count == 3)

        // The in-memory repository used by previews and tests follows the same rules.
        let memory = InMemoryBookChapterRepository()
        await memory.save(chapters, bookURL: "book")
        try await memory.updateChapterMetadata(bookURL: "book", chapterURL: "u2", title: "改2",
                                           imageURL: "https://img.test/2.jpg")
        let restored = await memory.load(bookURL: "book")
        #expect(restored.map(\.title) == ["原0", "原1", "改2"])
        #expect(restored[2].imageURL == "https://img.test/2.jpg")
        #expect(await memory.load(bookURL: "other").isEmpty)
    }
}
