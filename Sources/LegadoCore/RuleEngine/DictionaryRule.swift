import Foundation

/// A user-importable dictionary rule in the Android Legado `dictRule` format.
/// `urlRule` builds the lookup request with `{{key}}` / `searchKey`, and
/// `showRule` extracts the definition from the response. An empty `showRule`
/// means the response body is shown as-is.
public struct DictRule: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public var urlRule: String
    public var showRule: String
    public var enabled: Bool
    public var sortNumber: Int

    public var id: String { name }

    public init(
        name: String = "",
        urlRule: String = "",
        showRule: String = "",
        enabled: Bool = true,
        sortNumber: Int = 0
    ) {
        self.name = name
        self.urlRule = urlRule
        self.showRule = showRule
        self.enabled = enabled
        self.sortNumber = sortNumber
    }

    private enum CodingKeys: String, CodingKey {
        case name, urlRule, showRule, enabled, enable, sortNumber
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = (try values.decodeIfPresent(String.self, forKey: .name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        urlRule = try values.decodeIfPresent(String.self, forKey: .urlRule) ?? ""
        showRule = try values.decodeIfPresent(String.self, forKey: .showRule) ?? ""
        if let enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) {
            self.enabled = enabled
        } else {
            self.enabled = try values.decodeIfPresent(Bool.self, forKey: .enable) ?? true
        }
        sortNumber = try values.decodeIfPresent(Int.self, forKey: .sortNumber) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(name, forKey: .name)
        try values.encode(urlRule, forKey: .urlRule)
        try values.encode(showRule, forKey: .showRule)
        try values.encode(enabled, forKey: .enabled)
        try values.encode(sortNumber, forKey: .sortNumber)
    }

    /// Returns a validated copy with normalized name and URL rule.
    public func validated() throws -> Self {
        var rule = self
        rule.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.urlRule = urlRule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.name.isEmpty else { throw DictionaryRuleError.invalidRule("词典规则名称不能为空") }
        guard rule.name.count <= 120 else { throw DictionaryRuleError.invalidRule("词典规则名称过长") }
        guard !rule.urlRule.isEmpty else { throw DictionaryRuleError.invalidRule("词条 \(rule.name) 的搜索地址不能为空") }
        guard rule.urlRule.count <= 8_192 else { throw DictionaryRuleError.invalidRule("词条 \(rule.name) 的搜索地址过长") }
        guard rule.showRule.count <= 32_768 else { throw DictionaryRuleError.invalidRule("词条 \(rule.name) 的显示规则过长") }
        return rule
    }

    /// Validates a whole list and returns it sorted by `sortNumber`.
    public static func validated(_ rules: [DictRule]) throws -> [DictRule] {
        guard rules.count <= 2_000 else { throw DictionaryRuleError.invalidRule("词典规则数量超过上限") }
        var names = Set<String>()
        var result: [DictRule] = []
        result.reserveCapacity(rules.count)
        for rule in rules {
            let value = try rule.validated()
            guard names.insert(value.name).inserted else {
                throw DictionaryRuleError.invalidRule("词典规则名称重复：\(value.name)")
            }
            result.append(value)
        }
        return result.sorted { lhs, rhs in
            if lhs.sortNumber != rhs.sortNumber { return lhs.sortNumber < rhs.sortNumber }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

public enum DictionaryRuleError: Error, LocalizedError, Equatable, Sendable {
    case invalidTerm
    case invalidRule(String)
    case noEnabledRule
    case requestFailed(String)
    case httpStatus(Int)
    case responseTooLarge
    case ruleFailed(String)
    case emptyResult(String)

    public var errorDescription: String? {
        switch self {
        case .invalidTerm: "请选择要查询的文字。"
        case .invalidRule(let detail): detail
        case .noEnabledRule: "没有启用的词典规则。"
        case .requestFailed(let detail): "词典请求失败：\(detail)"
        case .httpStatus(let code): "词典服务器返回 HTTP \(code)。"
        case .responseTooLarge: "词典响应内容过大，已停止处理。"
        case .ruleFailed(let detail): "词典显示规则执行失败：\(detail)"
        case .emptyResult(let name): "词典“\(name)”没有返回释义。"
        }
    }
}

public struct DictionaryLookupResult: Equatable, Sendable {
    public let ruleName: String
    public let term: String
    public let content: String
    public let sourceURL: URL?

    public init(ruleName: String, term: String, content: String, sourceURL: URL? = nil) {
        self.ruleName = ruleName
        self.term = term
        self.content = content
        self.sourceURL = sourceURL
    }
}

/// Queries the enabled dictionary rules in order and returns the first
/// non-empty definition. When every rule fails the last error is thrown so
/// callers can either show it or fall back to the system dictionary.
public struct DictionaryRuleService: Sendable {
    public static let maximumResponseBytes = 5 * 1_024 * 1_024
    public static let defaultTimeout: TimeInterval = 15

    private let transport: any HTTPTransport
    private let timeout: TimeInterval

    public init(transport: any HTTPTransport, timeout: TimeInterval = DictionaryRuleService.defaultTimeout) {
        self.transport = transport
        self.timeout = timeout
    }

    public init(timeout: TimeInterval = DictionaryRuleService.defaultTimeout) {
        self.init(transport: URLSessionHTTPTransport.shared, timeout: timeout)
    }

    public func lookup(word: String, in rules: [DictRule]) async throws -> DictionaryLookupResult {
        let term = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { throw DictionaryRuleError.invalidTerm }
        let candidates = rules
            .filter { $0.enabled && !$0.urlRule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { lhs, rhs in
                if lhs.sortNumber != rhs.sortNumber { return lhs.sortNumber < rhs.sortNumber }
                return lhs.name < rhs.name
            }
        guard !candidates.isEmpty else { throw DictionaryRuleError.noEnabledRule }

        var lastError: Error = DictionaryRuleError.noEnabledRule
        for rule in candidates {
            try Task.checkCancellation()
            do {
                return try await lookup(term: term, rule: rule)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
            }
        }
        throw lastError
    }

    private func lookup(term: String, rule: DictRule) async throws -> DictionaryLookupResult {
        let encoded = Self.percentEncoded(term)
        let context = URLTemplateContext(key: encoded, variables: ["key": encoded, "searchKey": encoded])
        let prepared: PreparedRequest
        do {
            prepared = try LegadoURLBuilder().prepare(rule.urlRule, context: context, defaultHeaders: [:])
        } catch {
            throw DictionaryRuleError.ruleFailed("\(rule.name)：\(error.localizedDescription)")
        }
        try Task.checkCancellation()
        var request = prepared.urlRequest(timeout: timeout, handleCookies: true)
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("text/html, application/json;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
        }

        let response: HTTPResponse
        do {
            response = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw DictionaryRuleError.requestFailed("\(rule.name)：\(error.localizedDescription)")
        }
        try Task.checkCancellation()
        guard (200...299).contains(response.statusCode) else {
            throw DictionaryRuleError.httpStatus(response.statusCode)
        }
        guard response.data.count <= Self.maximumResponseBytes else {
            throw DictionaryRuleError.responseTooLarge
        }

        let body = response.decodedText
        let showRule = rule.showRule.trimmingCharacters(in: .whitespacesAndNewlines)
        if showRule.isEmpty {
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DictionaryRuleError.emptyResult(rule.name)
            }
            return DictionaryLookupResult(ruleName: rule.name, term: term, content: body, sourceURL: response.finalURL)
        }

        let evaluation = await RuleEngine().evaluate(showRule, inText: body, baseURL: response.finalURL.absoluteString)
        try Task.checkCancellation()
        if let failure = evaluation.diagnostics.first(where: { $0.severity == .error }) {
            throw DictionaryRuleError.ruleFailed("\(rule.name)：\(failure.message)")
        }
        let text = evaluation.firstString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { throw DictionaryRuleError.emptyResult(rule.name) }
        return DictionaryLookupResult(ruleName: rule.name, term: term, content: text, sourceURL: response.finalURL)
    }

    /// Encodes the query so `{{key}}` cannot inject extra parameters or path segments.
    public static func percentEncoded(_ term: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return term.addingPercentEncoding(withAllowedCharacters: allowed) ?? term
    }
}
/// Decodes dictionary rules from the Android Legado `dictRule` export formats:
/// a JSON array, a single object, or an object wrapping `dictRules` / `items`.
public enum DictRuleImporter {
    public static func decode(_ data: Data) throws -> [DictRule] {
        guard let text = documentText(data) else {
            throw DictionaryRuleError.invalidRule("无法读取词典规则文件的文字编码，请使用 UTF-8。")
        }
        let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard let first = trimmed.first else {
            throw DictionaryRuleError.invalidRule("词典规则内容为空")
        }
        let payload = Data(trimmed.utf8)
        let decoder = JSONDecoder()
        let rules: [DictRule]
        switch first {
        case "[":
            do { rules = try decoder.decode([DictRule].self, from: payload) } catch {
                throw DictionaryRuleError.invalidRule("无法解析词典规则 JSON。")
            }
        case "{":
            guard let value = try? JSONValue.decode(data: payload) else {
                throw DictionaryRuleError.invalidRule("无法解析词典规则 JSON。")
            }
            if let nested = value["dictRules"] ?? value["items"], case .array(let items) = nested {
                do { rules = try decoder.decode([DictRule].self, from: JSONEncoder().encode(JSONValue.array(items))) } catch {
                    throw DictionaryRuleError.invalidRule("无法解析词典规则 JSON。")
                }
            } else {
                do { rules = [try decoder.decode(DictRule.self, from: payload)] } catch {
                    throw DictionaryRuleError.invalidRule("无法解析词典规则 JSON。")
                }
            }
        default:
            throw DictionaryRuleError.invalidRule("请选择包含词典规则的 JSON 文件。")
        }
        guard !rules.isEmpty else { throw DictionaryRuleError.invalidRule("词典规则内容为空") }
        return try DictRule.validated(rules)
    }

    /// Parses pasted JSON, an http(s) URL or a Legado reading token.
    public static func importText(_ text: String) async throws -> [DictRule] {
        let input = try RuleImportInput.parse(text, kind: "dictRule")
        let data = try await input.documentData()
        return try decode(data)
    }

    private static func documentText(_ data: Data) -> String? {
        if let encoding = HTTPTextDecoder.bomEncoding(data) {
            return String(data: HTTPTextDecoder.removingBOM(data), encoding: encoding)
        }
        if data.first == 0 { return String(data: data, encoding: .utf16BigEndian) }
        if data.dropFirst().first == 0 { return String(data: data, encoding: .utf16LittleEndian) }
        return String(data: data, encoding: .utf8)
    }
}
