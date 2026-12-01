import Foundation

enum Jisho {
    /// Jisho takes the search as a path component. It copes with more than a
    /// dictionary form: a conjugated verb, or a phrase it splits into words.
    static func searchURL(for text: String) -> URL? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        guard !query.isEmpty, let path = query.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: "https://jisho.org/search/\(path)")
    }

    /// The same search as JSON: the words jisho.org's search page lists, a
    /// conjugated form found under its dictionary form (誘った → 誘う).
    static func apiURL(for text: String) -> URL? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        var components = URLComponents(string: "https://jisho.org/api/v1/search/words")!
        components.queryItems = [URLQueryItem(name: "keyword", value: query)]
        return components.url
    }

    /// The first words of a search, which are the ones that match; the rest
    /// of a page are words that merely contain the text.
    static let entryLimit = 5

    enum SearchError: LocalizedError {
        case badStatus(Int)

        var errorDescription: String? {
            switch self {
            case .badStatus(let code): "jisho.org returned HTTP \(code)"
            }
        }
    }

    /// jisho.org's entries for the text, as it has them, in English. Nothing
    /// is kept: no cache, no cookies.
    static func search(
        _ text: String, session: URLSession = URLSession(configuration: .ephemeral)
    ) async throws -> [DictionaryEntry] {
        guard let url = apiURL(for: text) else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw SearchError.badStatus(status) }
        return try entries(fromAPI: data)
    }

    /// The API's words as the panel's entries: the headword and its reading,
    /// "Common word" and the JLPT level as tags, and each meaning under its
    /// parts of speech, with jisho.org's notes on it. A meaning with no part
    /// of speech shares the one before it, as on jisho.org. Wikipedia's
    /// articles, which jisho.org mixes in by title, are not meanings.
    static func entries(fromAPI data: Data) throws -> [DictionaryEntry] {
        struct Response: Decodable {
            var data: [Word]
        }
        struct Word: Decodable {
            var slug: String?
            var is_common: Bool?
            var jlpt: [String]?
            var japanese: [Form]?
            var senses: [WordSense]?
        }
        struct Form: Decodable {
            var word: String?
            var reading: String?
        }
        struct WordSense: Decodable {
            var english_definitions: [String]?
            var parts_of_speech: [String]?
            var tags: [String]?
            var info: [String]?
            var see_also: [String]?
        }
        let words = try JSONDecoder().decode(Response.self, from: data).data
        var entries: [DictionaryEntry] = []
        for word in words where entries.count < entryLimit {
            let senses = (word.senses ?? []).filter {
                $0.parts_of_speech != ["Wikipedia definition"] && !($0.english_definitions ?? []).isEmpty
            }
            let form = word.japanese?.first
            guard !senses.isEmpty, let headword = form?.word ?? form?.reading ?? word.slug else { continue }
            var tags: [String] = []
            if word.is_common == true { tags.append(commonTag) }
            tags += (word.jlpt ?? []).map { $0.replacingOccurrences(of: "jlpt-", with: "JLPT ").uppercased() }
            entries.append(DictionaryEntry(
                id: entries.count, headword: headword, reading: form?.reading ?? "", tags: tags,
                senses: senses.enumerated().map { index, sense in
                    let seeAlso = (sense.see_also ?? []).map { "See also \($0)" }
                    return Sense(
                        id: index,
                        partOfSpeech: (sense.parts_of_speech ?? []).joined(separator: ", "),
                        definition: (sense.english_definitions ?? []).joined(separator: "; "),
                        note: ((sense.tags ?? []) + (sense.info ?? []) + seeAlso).joined(separator: ", ")
                    )
                }
            ))
        }
        return entries
    }

    /// jisho.org's green tag.
    static let commonTag = "Common word"
}
