import Foundation

/// jisho.org's "Show inflections": a table of a verb's or an i-adjective's
/// forms. jisho.org builds it in the browser from the word and its part of
/// speech, by rule, without asking its server; these are the same rules,
/// for the same words, so the table is the one jisho.org shows.
struct InflectionTable: Equatable {
    /// One inflected form; `furigana` is the reading of its first kanji
    /// where that changes with the form, as 来る's does.
    struct Form: Equatable {
        var text: String
        var furigana: String? = nil
    }

    struct Row: Equatable {
        var label: String
        var affirmative: Form
        var negative: Form
    }

    let word: String
    /// jisho.org's caption: the part of speech, as the entry gives it.
    let caption: String
    let rows: [Row]

    /// The table jisho.org shows for `word` under `partOfSpeech` (the API's
    /// wording), or nil where jisho.org offers none.
    init?(word: String, partOfSpeech: String) {
        guard let code = Self.code(of: partOfSpeech), let rows = Self.rows(of: word, code: code) else { return nil }
        self.word = word
        caption = partOfSpeech
        self.rows = rows
    }

    /// The table for the first part of speech among the entry's meanings
    /// that has one, as jisho.org picks it.
    init?(entry: DictionaryEntry) {
        for sense in entry.senses {
            for partOfSpeech in sense.partOfSpeech.components(separatedBy: ", ") {
                if let table = InflectionTable(word: entry.headword, partOfSpeech: partOfSpeech) {
                    self = table
                    return
                }
            }
        }
        return nil
    }

    /// The API's part of speech as JMdict's code, for the classes jisho.org
    /// inflects; not the irregular godan verbs (ある, 問う), which it has no
    /// rule for.
    static func code(of partOfSpeech: String) -> String? {
        let godan = ["u": "u", "ku": "k", "gu": "g", "su": "s", "tsu": "t", "nu": "n", "bu": "b", "mu": "m", "ru": "r"]
        switch partOfSpeech {
        case "Ichidan verb": return "v1"
        case "Godan verb - Iku/Yuku special class": return "v5k-s"
        case "Kuru verb - special class": return "vk"
        case "Suru verb - included": return "vs-i"
        case "I-adjective (keiyoushi)": return "adj-i"
        default:
            let prefix = "Godan verb with '", suffix = "' ending"
            guard partOfSpeech.hasPrefix(prefix), partOfSpeech.hasSuffix(suffix) else { return nil }
            return godan[String(partOfSpeech.dropFirst(prefix.count).dropLast(suffix.count))].map { "v5" + $0 }
        }
    }

    /// The table as text, for the LLM.
    var text: String {
        func show(_ form: Form) -> String {
            form.furigana.map { "\(form.text)（\($0)）" } ?? form.text
        }
        let lines = ["jisho.org 上「\(word)」（\(caption)）的活用表，每行为 形式：肯定｜否定"]
            + rows.map { "\($0.label)：\(show($0.affirmative))｜\(show($0.negative))" }
        return lines.joined(separator: "\n")
    }

    /// Godan stems by ending: renyōkei (ます), mizenkei (ない), the
    /// imperative and potential stem, and the stem of た and て.
    private static let godanStems: [String: [String]] = [
        "u": ["い", "わ", "え", "っ"], "k": ["き", "か", "け", "い"], "k-s": ["き", "か", "け", "っ"],
        "g": ["ぎ", "が", "げ", "い"], "m": ["み", "ま", "め", "ん"], "n": ["に", "な", "ね", "ん"],
        "r": ["り", "ら", "れ", "っ"], "b": ["び", "ば", "べ", "ん"], "s": ["し", "さ", "せ", "し"],
        "t": ["ち", "た", "て", "っ"],
    ]

    private static func rows(of word: String, code: String) -> [Row]? {
        func row(_ label: String, _ affirmative: String, _ negative: String) -> Row {
            Row(label: label, affirmative: Form(text: affirmative), negative: Form(text: negative))
        }
        switch code {
        case "adj-i":
            guard word.hasSuffix("い") else { return nil }
            let stem = String(word.dropLast())
            return [row("Non-past", word, stem + "くない"), row("Past", stem + "かった", stem + "くなかった")]
        case "v1":
            guard word.hasSuffix("る") else { return nil }
            let s = String(word.dropLast())
            return verbRows(
                plain: word, renyo: s, mizen: s, ta: s + "た", te: s + "て",
                potential: (s + "られる", s + "られない"), passive: s + "られ", causative: s + "させ",
                imperative: s + "ろ"
            )
        case "vk":
            guard word.hasSuffix("る") else { return nil }
            return kuruRows(word)
        case "vs-i":
            // jisho.org writes 為る's forms as 為ない under し; they are
            // given here as they are read.
            if word == "する" || word == "為る" { return suruRows(base: "", potential: "でき") }
            guard word.hasSuffix("する"), word.count > 2 else { return nil }
            let base = String(word.dropLast(2))
            return suruRows(base: base, potential: base + "でき")
        default:
            guard code.hasPrefix("v5"), let stems = godanStems[String(code.dropFirst(2))], word.count > 1 else {
                return nil
            }
            let s = String(word.dropLast())
            let (renyo, mizen, e, ta) = (s + stems[0], s + stems[1], s + stems[2], s + stems[3])
            // Endings in ぐ, む, ぬ and ぶ take だ and で.
            let voiced = ["g", "m", "n", "b"].contains(String(code.dropFirst(2)))
            return verbRows(
                plain: word, renyo: renyo, mizen: mizen, ta: ta + (voiced ? "だ" : "た"), te: ta + (voiced ? "で" : "て"),
                potential: (e + "る", e + "ない"), passive: mizen + "れ", causative: mizen + "せ", imperative: e
            )
        }
    }

    /// `passive` and `causative` are stems: 食べられ, 書かせ.
    private static func verbRows(
        plain: String, renyo: String, mizen: String, ta: String, te: String,
        potential: (String, String), passive: String, causative: String, imperative: String
    ) -> [Row] {
        func row(_ label: String, _ affirmative: String, _ negative: String) -> Row {
            Row(label: label, affirmative: Form(text: affirmative), negative: Form(text: negative))
        }
        return [
            row("Non-past", plain, mizen + "ない"),
            row("Non-past, polite", renyo + "ます", renyo + "ません"),
            row("Past", ta, mizen + "なかった"),
            row("Past, polite", renyo + "ました", renyo + "ませんでした"),
            row("Te-form", te, mizen + "なくて"),
            row("Potential", potential.0, potential.1),
            row("Passive", passive + "る", passive + "ない"),
            row("Causative", causative + "る", causative + "ない"),
            row("Causative Passive", causative + "られる", causative + "られない"),
            row("Imperative", imperative, plain + "な"),
        ]
    }

    /// 来る is read く, こ or き by form, which jisho.org shows over the
    /// kanji; written in kana, the reading is the spelling.
    private static func kuruRows(_ word: String) -> [Row] {
        let stem = String(word.dropLast())
        let kana = stem == "く"
        func form(_ reading: String, _ ending: String) -> Form {
            kana ? Form(text: reading + ending) : Form(text: stem + ending, furigana: reading)
        }
        func row(_ label: String, _ affirmative: (String, String), _ negative: (String, String)) -> Row {
            Row(label: label, affirmative: form(affirmative.0, affirmative.1), negative: form(negative.0, negative.1))
        }
        return [
            row("Non-past", ("く", "る"), ("こ", "ない")),
            row("Non-past, polite", ("き", "ます"), ("き", "ません")),
            row("Past", ("き", "た"), ("こ", "なかった")),
            row("Past, polite", ("き", "ました"), ("き", "ませんでした")),
            row("Te-form", ("き", "て"), ("こ", "なくて")),
            row("Potential", ("こ", "られる"), ("こ", "られない")),
            row("Passive", ("こ", "られる"), ("こ", "られない")),
            row("Causative", ("こ", "させる"), ("こ", "させない")),
            row("Causative Passive", ("こ", "させられる"), ("こ", "させられない")),
            row("Imperative", ("こ", "い"), ("く", "るな")),
        ]
    }

    private static func suruRows(base: String, potential: String) -> [Row] {
        func row(_ label: String, _ affirmative: String, _ negative: String) -> Row {
            Row(label: label, affirmative: Form(text: affirmative), negative: Form(text: negative))
        }
        let b = base
        return [
            row("Non-past", b + "する", b + "しない"),
            row("Non-past, polite", b + "します", b + "しません"),
            row("Past", b + "した", b + "しなかった"),
            row("Past, polite", b + "しました", b + "しませんでした"),
            row("Te-form", b + "して", b + "しなくて"),
            row("Potential", potential + "る", potential + "ない"),
            row("Passive", b + "される", b + "されない"),
            row("Causative", b + "させる", b + "させない"),
            row("Causative Passive", b + "させられる", b + "させられない"),
            row("Imperative", b + "しろ", b + "するな"),
        ]
    }
}
