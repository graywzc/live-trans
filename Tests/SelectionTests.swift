import XCTest
@testable import LiveTrans

final class JishoTests: XCTestCase {
    func testSearchURLPercentEncodesJapanese() {
        XCTAssertEqual(
            Jisho.searchURL(for: "食べる")?.absoluteString,
            "https://jisho.org/search/%E9%A3%9F%E3%81%B9%E3%82%8B"
        )
    }

    func testSearchURLKeepsTheWholeSelectionInOnePathComponent() {
        XCTAssertEqual(
            Jisho.searchURL(for: " a/b c?\n")?.absoluteString,
            "https://jisho.org/search/a%2Fb%20c%3F"
        )
    }

    func testNothingToSearchFor() {
        XCTAssertNil(Jisho.searchURL(for: " \n"))
        XCTAssertNil(Jisho.apiURL(for: " \n"))
    }

    func testTheAPITakesTheSelectionAsItsKeyword() {
        XCTAssertEqual(
            Jisho.apiURL(for: " 食べ た\n")?.absoluteString,
            "https://jisho.org/api/v1/search/words?keyword=%E9%A3%9F%E3%81%B9%20%E3%81%9F"
        )
    }

    /// Shaped like jisho.org's answer for 辛い, cut down.
    func testTheAPIsWordsBecomeEntries() throws {
        let json = #"""
            {"meta": {"status": 200}, "data": [
              {"slug": "辛い", "is_common": true, "tags": [], "jlpt": ["jlpt-n5"],
               "japanese": [{"word": "辛い", "reading": "からい"}],
               "senses": [
                 {"english_definitions": ["spicy", "hot"], "parts_of_speech": ["I-adjective (keiyoushi)"],
                  "tags": [], "info": [], "see_also": []},
                 {"english_definitions": ["painful", "bitter"], "parts_of_speech": [],
                  "tags": ["Usually written using kana alone"], "info": ["esp. of feelings"], "see_also": ["辛い つらい"]}]},
              {"slug": "5180c2f2d5dda7b2c600b1b0", "is_common": false, "tags": [], "jlpt": [],
               "japanese": [{"word": "辛い"}],
               "senses": [{"english_definitions": ["A film"], "parts_of_speech": ["Wikipedia definition"]}]},
              {"slug": "からい", "is_common": false, "tags": [], "jlpt": [],
               "japanese": [{"reading": "からい"}],
               "senses": [{"english_definitions": ["salty"], "parts_of_speech": ["Expression"]}]}
            ]}
            """#
        let entries = try Jisho.entries(fromAPI: Data(json.utf8))
        XCTAssertEqual(entries.map(\.headword), ["辛い", "からい"], "a Wikipedia title is not a word")
        XCTAssertEqual(entries.map(\.id), [0, 1])
        XCTAssertEqual(entries[0].reading, "からい")
        XCTAssertEqual(entries[0].tags, [Jisho.commonTag, "JLPT N5"])
        XCTAssertEqual(entries[0].senses.map(\.definition), ["spicy; hot", "painful; bitter"])
        XCTAssertEqual(entries[0].senses.map(\.partOfSpeech), ["I-adjective (keiyoushi)", ""])
        XCTAssertEqual(
            entries[0].senses[1].note, "Usually written using kana alone, esp. of feelings, See also 辛い つらい"
        )
        XCTAssertEqual(entries[1].tags, [])
    }

    func testRecordingsAreReadOffTheSearchPage() {
        let html = """
            <div class="concept_light-status">
            <audio id="audio_辛い:からい" preload="none"><source src="//cdn.example/audio/aa11.mp3" type="audio/mpeg"></source>\
            <source src="//cdn.example/audio_ogg/aa11.ogg" type="audio/ogg"></source></audio>
            <a class="concept_audio" data-id="audio_辛い:からい">Play audio</a>
            <audio id="audio_辛い:つらい" preload="none">
              <source src="https://cdn.example/audio/bb22.mp3" type="audio/mpeg"></source></audio>
            <audio id="audio_塩:しお" preload="none"><source src="http://cdn.example/audio/cc33.mp3"></source></audio>
            </div>
            """
        let recordings = Jisho.recordings(fromSearchPage: html)
        XCTAssertEqual(recordings, [
            "辛い:からい": URL(string: "https://cdn.example/audio/aa11.mp3")!,
            "辛い:つらい": URL(string: "https://cdn.example/audio/bb22.mp3")!,
        ], "by word and reading; nothing fetched in the clear")
        XCTAssertEqual(Jisho.recordings(fromSearchPage: "<html></html>"), [:])

        // An entry gets the recording of its own reading, or none.
        let entries = Jisho.adding(recordings, to: [
            DictionaryEntry(id: 0, headword: "辛い", reading: "つらい"),
            DictionaryEntry(id: 1, headword: "辛い", reading: "からい"),
            DictionaryEntry(id: 2, headword: "辛味", reading: "からみ"),
        ])
        XCTAssertEqual(entries.map(\.audio?.lastPathComponent), ["bb22.mp3", "aa11.mp3", nil])
    }

    func testNoMoreThanTheFirstWords() throws {
        let word = #"{"japanese": [{"word": "語"}], "senses": [{"english_definitions": ["word"], "parts_of_speech": []}]}"#
        let json = #"{"data": ["# + Array(repeating: word, count: 9).joined(separator: ",") + "]}"
        XCTAssertEqual(try Jisho.entries(fromAPI: Data(json.utf8)).count, Jisho.entryLimit)
    }
}

final class RubySelectionMapTests: XCTestCase {
    /// 食べる、学校 over two lines, every character 20 wide:
    ///
    ///     食 べる 、      y 10...30
    ///     学校            y 50...70
    private let map = RubySelectionMap(
        tokens: [
            RubyToken(base: "食", reading: "た"),
            RubyToken(base: "べる", continuesWord: true),
            RubyToken(base: "、", gluesToPrevious: true),
            RubyToken(base: "学校", reading: "がっこう"),
        ],
        frames: [
            0: CGRect(x: 0, y: 10, width: 20, height: 20),
            1: CGRect(x: 20, y: 10, width: 40, height: 20),
            2: CGRect(x: 60, y: 10, width: 20, height: 20),
            // The reading is wider than the word, which sits centred under it.
            3: CGRect(x: 10, y: 50, width: 40, height: 20),
        ],
        fontSize: 20
    )

    func testPositionIsTheNearestCharacterBoundary() {
        XCTAssertEqual(map.position(at: CGPoint(x: 4, y: 20)), 0)
        XCTAssertEqual(map.position(at: CGPoint(x: 16, y: 20)), 1)
        XCTAssertEqual(map.position(at: CGPoint(x: 38, y: 20)), 2)
        XCTAssertEqual(map.position(at: CGPoint(x: 58, y: 20)), 3)
    }

    func testPointsOutsideTheTextStillHaveAPosition() {
        XCTAssertEqual(map.position(at: CGPoint(x: -50, y: -50)), 0)
        XCTAssertEqual(map.position(at: CGPoint(x: 500, y: 20)), 4)
        XCTAssertEqual(map.position(at: CGPoint(x: 0, y: 60)), 4)
        XCTAssertEqual(map.position(at: CGPoint(x: 500, y: 500)), 6)
    }

    func testAReadingBelongsToTheLineBelowIt() {
        XCTAssertEqual(map.position(at: CGPoint(x: 31, y: 40)), 5)
    }

    func testDoubleClickTakesTheWholeWord() {
        XCTAssertEqual(map.wordRange(at: CGPoint(x: 5, y: 20)), 0..<3)
        XCTAssertEqual(map.wordRange(at: CGPoint(x: 50, y: 20)), 0..<3)
        XCTAssertEqual(map.wordRange(at: CGPoint(x: 70, y: 20)), 3..<4)
        XCTAssertEqual(map.wordRange(at: CGPoint(x: 30, y: 60)), 4..<6)
        XCTAssertNil(map.wordRange(at: CGPoint(x: 300, y: 20)))
    }

    func testSelectedText() {
        XCTAssertEqual(map.text(in: 0..<3), "食べる")
        XCTAssertEqual(map.text(in: 4..<6), "学校")
    }

    func testHighlightIsOneRectanglePerLine() {
        let rects = map.rects(for: 1..<5)
        XCTAssertEqual(rects.count, 2)
        XCTAssertEqual(rects[0].minX, 20, accuracy: 0.5)
        XCTAssertEqual(rects[0].maxX, 80, accuracy: 0.5)
        XCTAssertEqual(rects[1].minX, 10, accuracy: 0.5)
        XCTAssertEqual(rects[1].maxX, 30, accuracy: 0.5)
    }

    func testBoundariesFollowGlyphWidths() {
        let fractions = RubySelectionMap.boundaryFractions(of: "iW漢", fontSize: 20)
        XCTAssertEqual(fractions.count, 4)
        XCTAssertEqual(fractions.first, 0)
        XCTAssertEqual(fractions.last, 1)
        XCTAssertEqual(fractions, fractions.sorted())
        // "i" is much narrower than "W".
        XCTAssertLessThan(fractions[1], fractions[2] - fractions[1])
    }
}
