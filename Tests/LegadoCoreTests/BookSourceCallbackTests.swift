import Foundation
import Testing
@testable import LegadoCore

struct BookSourceCallbackTests {
    private func makeSource(callback: String?) -> BookSource {
        var source = BookSource(bookSourceUrl: "https://callback.invalid", bookSourceName: "回调源")
        source.eventListener = true
        var rule = ContentRule()
        rule.callBackJs = callback
        source.ruleContent = rule
        return source
    }

    private func makeBook() -> Book {
        Book(bookUrl: "https://callback.invalid/book/1", name: "测试书", author: "作者", origin: "https://callback.invalid")
    }

    private func makeChapter() -> BookChapter {
        BookChapter(url: "/chapter/9", title: "第九章", bookUrl: "https://callback.invalid/book/1", index: 9)
    }

    @Test func disabledOrEmptyCallbacksLeaveOriginalActionUntouched() async {
        let book = makeBook()
        let chapter = makeChapter()
        var source = makeSource(callback: nil)
        let service = BookSourceCallbackService()

        let disabled = await service.gateButton(event: .clickCustomButton, source: source, book: book, chapter: chapter)
        #expect(disabled.shouldProceed)
        #expect(!disabled.scriptRan)

        source.eventListener = false
        source.ruleContent?.callBackJs = "false"
        let off = await service.gateButton(event: .clickCustomButton, source: source, book: book, chapter: chapter)
        #expect(off.shouldProceed)
        #expect(!off.scriptRan)

        source.eventListener = true
        source.ruleContent?.callBackJs = ""
        let empty = await service.gateButton(event: .clickCustomButton, source: source, book: book, chapter: chapter)
        #expect(empty.shouldProceed)
        #expect(!empty.scriptRan)
    }

    @Test func buttonGateTruthyConsumesActionAndFalsyAllowsIt() async {
        let book = makeBook()
        let chapter = makeChapter()
        let service = BookSourceCallbackService()

        var source = makeSource(callback: "event === 'clickCustomButton' && result === '42'")
        let consumed = await service.gateButton(event: .clickCustomButton, source: source, book: book, chapter: chapter, result: "42")
        #expect(!consumed.shouldProceed)
        #expect(consumed.scriptRan)

        for falsy in ["false", "0", "0.0", "no", "not", "null", ""] {
            source.ruleContent?.callBackJs = "(\(falsy))"
            let result = await service.gateButton(event: .clickCustomButton, source: source, book: book, chapter: chapter)
            #expect(result.shouldProceed, "expected \(falsy) to let the original action continue")
        }

        source.ruleContent?.callBackJs = "'true'"
        #expect(!(await service.gateButton(event: .clickCustomButton, source: source, book: book, chapter: chapter).shouldProceed))
    }

    @Test func failedGateBlocksActionAndReportsError() async {
        let source = makeSource(callback: "throw new Error('boom')")
        let gate = await BookSourceCallbackService().gateButton(
            event: .clickShareBook,
            source: source,
            book: makeBook()
        )
        #expect(!gate.shouldProceed)
        #expect(gate.scriptRan)
        #expect(gate.errorMessage?.contains("boom") == true)
    }

    @Test func bookCallbackBindsEventResultAndNativeEntities() async {
        let source = makeSource(callback: """
            event + '|' + result + '|' + book.getName() + '|' + chapter.getTitle() + '|' + book.getUrl()
            """)
        let execution = await BookSourceCallbackService().fireBookEvent(
            .saveRead,
            source: source,
            book: makeBook(),
            chapter: makeChapter(),
            result: "123"
        )
        #expect(execution.scriptRan)
        #expect(execution.errorMessage == nil)
        #expect(execution.value == .string("saveRead|123|测试书|第九章|https://callback.invalid/book/1"))
    }

    @Test func sourceCallbackUsesNullBookAndChapterAndDoesNotNeedEventListenerToggle() async {
        var source = makeSource(callback: "event + '|' + (book === null) + '|' + (chapter === null) + '|' + (result === null)")
        source.eventListener = false
        let execution = await BookSourceCallbackService().fireSourceEvent(.startShelfRefresh, source: source)
        #expect(execution.scriptRan)
        #expect(execution.value == .string("startShelfRefresh|true|true|true"))

        source.ruleContent?.callBackJs = nil
        #expect(!(await BookSourceCallbackService().fireSourceEvent(.endShelfRefresh, source: source).scriptRan))
    }

    @Test func payActionReturnsURLRefreshNoneAndFailure() async {
        let book = makeBook()
        let chapter = makeChapter()
        var source = makeSource(callback: "true")
        source.ruleContent?.payAction = """
            'https://pay.invalid/' + baseUrl + '|' + title + '|' + (result === null) + '|' + (src === null) + '|' + chapter.getTitle() + '|' + book.getName()
            """
        let service = BookSourceCallbackService()
        let url = await service.payAction(source: source, book: book, chapter: chapter)
        #expect(url == .openURL("https://pay.invalid//chapter/9|第九章|true|true|第九章|测试书"))

        source.ruleContent?.payAction = "'HTTPS://pay.invalid/chapter?id=9'"
        #expect(await service.payAction(source: source, book: book, chapter: chapter) == .openURL("HTTPS://pay.invalid/chapter?id=9"))

        source.ruleContent?.payAction = "'true'"
        #expect(await service.payAction(source: source, book: book, chapter: chapter) == .refreshContent)

        source.ruleContent?.payAction = "'false'"
        #expect(await service.payAction(source: source, book: book, chapter: chapter) == .none)

        source.ruleContent?.payAction = "throw new Error('pay failed')"
        guard case .failed(let message) = await service.payAction(source: source, book: book, chapter: chapter) else {
            Issue.record("expected payAction failure")
            return
        }
        #expect(message.contains("pay failed"))
    }

    @Test func callbackTimeoutIsReportedAndDoesNotHangCaller() async {
        let service = BookSourceCallbackService(
            scriptRunner: { _, _, _ in
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return .init(value: .bool(true), variables: [:])
            },
            bookEventTimeout: 0.02
        )
        let clock = ContinuousClock()
        let started = clock.now
        let gate = await service.gateButton(
            event: .clickCustomButton,
            source: makeSource(callback: "true"),
            book: makeBook()
        )
        #expect(!gate.shouldProceed)
        #expect(gate.scriptRan)
        #expect(gate.errorMessage?.contains("超时") == true)
        #expect(clock.now - started < .seconds(1))
    }

    @Test func truthinessMatchesAndroidStringExtension() {
        for value in ["true", "yes", "1", "anything", "  TRUE "] {
            #expect(BookSourceCallbackTruth.isTrue(value), "\(value) should be true")
        }
        for value in [nil, "", "  ", "null", "false", "FALSE", "no", "not", "0", "0.0"] {
            #expect(!BookSourceCallbackTruth.isTrue(value), "\(String(describing: value)) should be false")
        }
    }
}
