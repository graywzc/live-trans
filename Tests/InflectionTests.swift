import XCTest
@testable import LiveTrans

/// jisho.org's inflection tables, class by class, against the forms as a
/// textbook gives them.
final class InflectionTests: XCTestCase {
    private func forms(_ word: String, _ partOfSpeech: String) throws -> [String] {
        let table = try XCTUnwrap(InflectionTable(word: word, partOfSpeech: partOfSpeech), word)
        return table.rows.flatMap { [$0.affirmative.text, $0.negative.text] }
    }

    private let labels = [
        "Non-past", "Non-past, polite", "Past", "Past, polite", "Te-form", "Potential", "Passive", "Causative",
        "Causative Passive", "Imperative",
    ]

    func testGodan() throws {
        XCTAssertEqual(try forms("照る", "Godan verb with 'ru' ending"), [
            "照る", "照らない", "照ります", "照りません", "照った", "照らなかった", "照りました", "照りませんでした",
            "照って", "照らなくて", "照れる", "照れない", "照られる", "照られない", "照らせる", "照らせない",
            "照らせられる", "照らせられない", "照れ", "照るな",
        ])
        XCTAssertEqual(InflectionTable(word: "照る", partOfSpeech: "Godan verb with 'ru' ending")?.rows.map(\.label), labels)
        let 買 = try forms("買う", "Godan verb with 'u' ending")
        XCTAssertEqual(Array(買.prefix(5)), ["買う", "買わない", "買います", "買いません", "買った"])
        let 読 = try forms("読む", "Godan verb with 'mu' ending")
        XCTAssertEqual([読[4], 読[8]], ["読んだ", "読んで"])
        let 泳 = try forms("泳ぐ", "Godan verb with 'gu' ending")
        XCTAssertEqual([泳[4], 泳[8]], ["泳いだ", "泳いで"])
        let 書 = try forms("書く", "Godan verb with 'ku' ending")
        XCTAssertEqual([書[4], 書[8], 書[10]], ["書いた", "書いて", "書ける"])
        let 話 = try forms("話す", "Godan verb with 'su' ending")
        XCTAssertEqual([話[4], 話[8]], ["話した", "話して"])
        let 待 = try forms("待つ", "Godan verb with 'tsu' ending")
        XCTAssertEqual([待[1], 待[4]], ["待たない", "待った"])
        let 死 = try forms("死ぬ", "Godan verb with 'nu' ending")
        XCTAssertEqual([死[4], 死[18]], ["死んだ", "死ね"])
        let 遊 = try forms("遊ぶ", "Godan verb with 'bu' ending")
        XCTAssertEqual(遊[8], "遊んで")
        let 行 = try forms("行く", "Godan verb - Iku/Yuku special class")
        XCTAssertEqual([行[4], 行[8]], ["行った", "行って"])
    }

    func testIchidan() throws {
        XCTAssertEqual(try forms("食べる", "Ichidan verb"), [
            "食べる", "食べない", "食べます", "食べません", "食べた", "食べなかった", "食べました", "食べませんでした",
            "食べて", "食べなくて", "食べられる", "食べられない", "食べられる", "食べられない", "食べさせる", "食べさせない",
            "食べさせられる", "食べさせられない", "食べろ", "食べるな",
        ])
    }

    func testKuruShowsTheReadingOfItsKanji() throws {
        let table = try XCTUnwrap(InflectionTable(word: "来る", partOfSpeech: "Kuru verb - special class"))
        XCTAssertEqual(table.rows[0].affirmative, .init(text: "来る", furigana: "く"))
        XCTAssertEqual(table.rows[0].negative, .init(text: "来ない", furigana: "こ"))
        XCTAssertEqual(table.rows[1].affirmative, .init(text: "来ます", furigana: "き"))
        XCTAssertEqual(table.rows[9].affirmative, .init(text: "来い", furigana: "こ"))
        XCTAssertEqual(table.rows[9].negative, .init(text: "来るな", furigana: "く"))
        XCTAssertTrue(table.text.contains("Non-past：来る（く）｜来ない（こ）"))
        XCTAssertEqual(try forms("くる", "Kuru verb - special class").prefix(3), ["くる", "こない", "きます"])
    }

    func testSuru() throws {
        let する = try forms("為る", "Suru verb - included")
        XCTAssertEqual([する[0], する[1], する[10], する[12], する[18]], ["する", "しない", "できる", "される", "しろ"])
        let 勉強 = try forms("勉強する", "Suru verb - included")
        XCTAssertEqual([勉強[0], 勉強[10], 勉強[14]], ["勉強する", "勉強できる", "勉強させる"])
    }

    func testIAdjective() throws {
        XCTAssertEqual(try forms("高い", "I-adjective (keiyoushi)"), ["高い", "高くない", "高かった", "高くなかった"])
    }

    /// As on jisho.org: not for a noun that takes する, a na-adjective, or
    /// the godan verbs it has no rule for.
    func testNoTableWhereJishoHasNone() {
        for partOfSpeech in [
            "Noun", "Suru verb", "Na-adjective (keiyodoshi)", "Godan verb with 'ru' ending (irregular verb)",
            "Godan verb with 'u' ending (special class)", "Transitive verb",
        ] {
            XCTAssertNil(InflectionTable(word: "有る", partOfSpeech: partOfSpeech), partOfSpeech)
        }
    }

    func testTheEntrysFirstPartOfSpeechWithATable() throws {
        let entry = DictionaryEntry(id: 0, headword: "照る", reading: "てる", senses: [
            Sense(id: 0, partOfSpeech: "Intransitive verb", definition: "x"),
            Sense(id: 1, partOfSpeech: "Godan verb with 'ru' ending, Intransitive verb", definition: "to shine"),
        ])
        XCTAssertEqual(InflectionTable(entry: entry)?.caption, "Godan verb with 'ru' ending")
        XCTAssertNil(InflectionTable(entry: DictionaryEntry(id: 0, headword: "猫", reading: "ねこ", senses: [
            Sense(id: 0, partOfSpeech: "Noun", definition: "cat"),
        ])))
    }
}
