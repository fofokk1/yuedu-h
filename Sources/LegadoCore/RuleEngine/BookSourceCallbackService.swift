import Foundation

/// Event names emitted by Legado's `SourceCallBack` bridge. Source authors
/// compare the JavaScript `event` binding against these exact strings.
public enum BookSourceCallbackEvent: String, CaseIterable, Sendable {
    case clickAuthor
    case longClickAuthor
    case clickBookName
    case longClickBookName
    case clickCustomButton
    case longClickCustomButton
    case clickShareBook
    case clickClearCache
    case clickCopyBookUrl
    case clickCopyTocUrl
    case clickCopyPlayUrl
    case clickBookLabel
    case longClickBookLabel
    case addBookShelf
    case delBookShelf
    case saveRead
    case startRead
    case endRead
    case startShelfRefresh
    case endShelfRefresh
}

public enum BookSourceCallbackError: Error, LocalizedError, Equatable, Sendable {
    case timedOut(seconds: TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .timedOut(let seconds):
            return "书源事件脚本执行超时（\(Int(seconds)) 秒）"
        }
    }
}

public struct BookSourceCallbackGate: Equatable, Sendable {
    /// Whether the original action may continue. Disabled callbacks always
    /// allow it; a falsy callback also allows it (the consumed truthy return
    /// value means the script handled the action itself). Evaluation failures
    /// block the action, matching Android's `SourceCallBack.gateButton`.
    public let shouldProceed: Bool
    public let scriptRan: Bool
    public let errorMessage: String?

    public init(shouldProceed: Bool, scriptRan: Bool, errorMessage: String? = nil) {
        self.shouldProceed = shouldProceed
        self.scriptRan = scriptRan
        self.errorMessage = errorMessage
    }
}

public struct BookSourceCallbackExecution: Equatable, Sendable {
    public let scriptRan: Bool
    public let value: JSONValue?
    public let errorMessage: String?

    public init(scriptRan: Bool, value: JSONValue? = nil, errorMessage: String? = nil) {
        self.scriptRan = scriptRan
        self.value = value
        self.errorMessage = errorMessage
    }
}

public enum BookSourcePayActionOutcome: Equatable, Sendable {
    case none
    case openURL(String)
    case refreshContent
    case failed(String)

    public var diagnosticMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// The small amount of truthiness used by `SourceCallBack` after evaluating a
/// script. Android's `String.isTrue()` treats blank/`null`/`false`/`no`/`not`/
/// `0`/`0.0` as falsy and everything else as truthy.
public enum BookSourceCallbackTruth {
    private static let falsy = Set(["false", "no", "not", "0", "0.0"])

    public static func isTrue(_ value: String?) -> Bool {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value != "null" else { return false }
        return !falsy.contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func isAbsoluteHTTPURL(_ value: String) -> Bool {
        let lowercased = value.lowercased()
        return lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://")
    }
}

typealias BookSourceScriptRunner = @Sendable (
    String,
    JSONValue,
    RuleExecutionContext
) async throws -> JavaScriptRuleResult

/// Implements the interactive callbacks exposed by Legado book sources:
/// button/share/cache/shelf gates (`callBackBtn`), fire-and-forget book/source
/// lifecycle events, and the chapter purchase script (`payAction`).
public struct BookSourceCallbackService: Sendable {
    private let runScript: BookSourceScriptRunner
    public var bookEventTimeout: TimeInterval
    public var sourceEventTimeout: TimeInterval
    public var payActionTimeout: TimeInterval

    public init(
        evaluator: JavaScriptRuleEvaluator = JavaScriptRuleEvaluator(),
        bookEventTimeout: TimeInterval = 60,
        sourceEventTimeout: TimeInterval = 30,
        payActionTimeout: TimeInterval = 60
    ) {
        self.bookEventTimeout = bookEventTimeout
        self.sourceEventTimeout = sourceEventTimeout
        self.payActionTimeout = payActionTimeout
        self.runScript = { script, result, context in
            try await evaluator.evaluateAsync(script: script, result: result, executionContext: context)
        }
    }

    init(
        scriptRunner: @escaping BookSourceScriptRunner,
        bookEventTimeout: TimeInterval = 60,
        sourceEventTimeout: TimeInterval = 30,
        payActionTimeout: TimeInterval = 60
    ) {
        self.bookEventTimeout = bookEventTimeout
        self.sourceEventTimeout = sourceEventTimeout
        self.payActionTimeout = payActionTimeout
        self.runScript = scriptRunner
    }

    public func isButtonCallbackEnabled(for source: BookSource?) -> Bool {
        guard let source, source.eventListener else { return false }
        return !(source.ruleContent?.callBackJs ?? "").isEmpty
    }

    public func hasPayAction(for source: BookSource?) -> Bool {
        guard let source else { return false }
        return !(source.ruleContent?.payAction ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Evaluates a `callBackBtn` gate. Disabled callbacks and falsy script
    /// results return `shouldProceed == true`; a truthy result consumes the
    /// action (the script handled it), and evaluation failures block it.
    /// This matches Android's `SourceCallBack.gateButton` (`noCall` runs when
    /// the result is not true).
    public func gateButton(
        event: BookSourceCallbackEvent,
        source: BookSource?,
        book: Book,
        chapter: BookChapter? = nil,
        result: String? = nil
    ) async -> BookSourceCallbackGate {
        guard isButtonCallbackEnabled(for: source), let source,
              let script = source.ruleContent?.callBackJs else {
            return .init(shouldProceed: true, scriptRan: false)
        }
        do {
            let value = try await execute(
                script: script,
                result: result.map(JSONValue.string) ?? .null,
                context: callbackContext(
                    event: event,
                    source: source,
                    book: book,
                    chapter: chapter,
                    result: result
                ),
                timeout: bookEventTimeout
            ).value
            return .init(shouldProceed: !BookSourceCallbackTruth.isTrue(value.stringValue), scriptRan: true)
        } catch {
            let message = Self.diagnosticMessage(source: source, event: event, error: error)
            DiagnosticLog.shared.record(.error, category: "书源回调", message: message)
            return .init(shouldProceed: false, scriptRan: true, errorMessage: message)
        }
    }

    /// Fire-and-forget book callback (`callBackBook`). Requires
    /// `eventListener` and a non-empty `callBackJs`, and uses a 60 second
    /// timeout by default.
    public func fireBookEvent(
        _ event: BookSourceCallbackEvent,
        source: BookSource?,
        book: Book?,
        chapter: BookChapter? = nil,
        result: String? = nil
    ) async -> BookSourceCallbackExecution {
        guard let source, let book, source.eventListener,
              let script = source.ruleContent?.callBackJs, !script.isEmpty else {
            return .init(scriptRan: false)
        }
        do {
            let value = try await execute(
                script: script,
                result: result.map(JSONValue.string) ?? .null,
                context: callbackContext(
                    event: event,
                    source: source,
                    book: book,
                    chapter: chapter,
                    result: result
                ),
                timeout: bookEventTimeout
            ).value
            return .init(scriptRan: true, value: value)
        } catch {
            let message = Self.diagnosticMessage(source: source, event: event, error: error)
            DiagnosticLog.shared.record(.error, category: "书源回调", message: message)
            return .init(scriptRan: true, errorMessage: message)
        }
    }

    /// Fire-and-forget source callback (`callBackSource`). Android only checks
    /// for a non-empty `callBackJs` here, so the source-level refresh events
    /// remain available even when `eventListener` was not toggled on.
    public func fireSourceEvent(
        _ event: BookSourceCallbackEvent,
        source: BookSource?
    ) async -> BookSourceCallbackExecution {
        guard let source, let script = source.ruleContent?.callBackJs, !script.isEmpty else {
            return .init(scriptRan: false)
        }
        do {
            let value = try await execute(
                script: script,
                result: .null,
                context: callbackContext(event: event, source: source, book: nil, chapter: nil, result: nil),
                timeout: sourceEventTimeout
            ).value
            return .init(scriptRan: true, value: value)
        } catch {
            let message = Self.diagnosticMessage(source: source, event: event, error: error)
            DiagnosticLog.shared.record(.error, category: "书源回调", message: message)
            return .init(scriptRan: true, errorMessage: message)
        }
    }

    /// Executes `ruleContent.payAction` with the same variables as Android's
    /// `ReadBookActivity.payAction`: `book`, `chapter`, `title`, `baseUrl`,
    /// `result == null`, and `src == null`. An absolute HTTP(S) result opens
    /// in the in-app browser; other truthy results refresh the current
    /// chapter/TOC cache.
    public func payAction(
        source: BookSource?,
        book: Book,
        chapter: BookChapter
    ) async -> BookSourcePayActionOutcome {
        guard let source,
              let script = source.ruleContent?.payAction,
              !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .none
        }
        do {
            let value = try await execute(
                script: script,
                result: .null,
                context: payActionContext(source: source, book: book, chapter: chapter),
                timeout: payActionTimeout
            ).value
            let text = value.stringValue
            if BookSourceCallbackTruth.isAbsoluteHTTPURL(text) {
                return .openURL(text)
            }
            return BookSourceCallbackTruth.isTrue(text) ? .refreshContent : .none
        } catch {
            let message = "书源「\(source.bookSourceName)」执行购买脚本失败：\(Self.describe(error))"
            DiagnosticLog.shared.record(.error, category: "书源回调", message: message)
            return .failed(message)
        }
    }

    private func callbackContext(
        event: BookSourceCallbackEvent,
        source: BookSource,
        book: Book?,
        chapter: BookChapter?,
        result: String?
    ) -> RuleExecutionContext {
        var context = RuleExecutionContext(
            baseURL: book?.bookUrl ?? source.bookSourceUrl,
            source: source,
            book: book,
            chapter: chapter,
            content: .null
        )
        var bindings: [String: JSONValue] = [
            "event": .string(event.rawValue),
            "result": result.map(JSONValue.string) ?? .null
        ]
        // Keep the native book/chapter objects installed by the evaluator when
        // present (scripts rely on getName/getUrl/getVariable); Java receives
        // null for absent values, whereas installBook/installChapter otherwise
        // create empty placeholder objects.
        if book == nil { bindings["book"] = .null }
        if chapter == nil { bindings["chapter"] = .null }
        context.scriptBindings = bindings
        return context
    }

    private func payActionContext(
        source: BookSource,
        book: Book,
        chapter: BookChapter
    ) -> RuleExecutionContext {
        var context = RuleExecutionContext(
            variables: ["title": chapter.title],
            baseURL: chapter.url,
            source: source,
            book: book,
            chapter: chapter,
            content: .null
        )
        context.scriptBindings = [
            "title": .string(chapter.title),
            "baseUrl": .string(chapter.url),
            "result": .null,
            "src": .null
        ]
        return context
    }

    private func execute(
        script: String,
        result: JSONValue,
        context: RuleExecutionContext,
        timeout: TimeInterval
    ) async throws -> JavaScriptRuleResult {
        let runner = runScript
        return try await withThrowingTaskGroup(of: JavaScriptRuleResult.self) { group in
            group.addTask {
                try await runner(script, result, context)
            }
            group.addTask {
                let clamped = max(0.001, timeout)
                try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                throw BookSourceCallbackError.timedOut(seconds: clamped)
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else {
                throw BookSourceCallbackError.timedOut(seconds: timeout)
            }
            return value
        }
    }

    private static func diagnosticMessage(
        source: BookSource,
        event: BookSourceCallbackEvent,
        error: Error
    ) -> String {
        "书源「\(source.bookSourceName)」执行回调事件 \(event.rawValue) 失败：\(describe(error))"
    }

    private static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let message = localized.errorDescription {
            return message
        }
        return error.localizedDescription
    }
}
