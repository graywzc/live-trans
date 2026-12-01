import Foundation

/// A question asked about the analyzed sentence, or about pictures pasted
/// with it, and the answer so far. With pictures, the words may be empty.
struct FollowUp: Equatable, Identifiable {
    let id: Int
    let question: String
    /// Text from the panel the question is about, quoted with Quote.
    var quote: Quote? = nil
    /// Pictures pasted with the question; with them, the words may be empty.
    var images: [PastedImage] = []
    /// The answer's text as the server wrote it.
    var raw = ""
    var error: String?

    var answer: String {
        FollowUpFormat.visible(raw)
    }

    /// What the LLM is asked: the question, after the quote it is about.
    var prompt: String {
        FollowUpFormat.question(question, quoting: quote)
    }
}

/// Text selected in the panel and quoted for the next question, with the
/// sentence it was selected under: an answer may quote any of several.
struct Quote: Equatable {
    let text: String
    /// None when the thread has no sentence, only questions about pictures.
    let sentence: String?
}

/// What the LLM is told for a follow-up question. Every sentence analyzed so
/// far is the context, with the questions asked in between, in the order they
/// came; it travels in the request, since the server has kept nothing of it.
enum FollowUpFormat {
    static let instructions = """
        你是日语讲解助手。用户在看日语视频时，先后请你分析了若干句日语，每句的翻译和逐词分析都已经给用户看过；\
        用户会就这些句子里的词汇、语法、用法等继续提问。问题通常是关于最近分析的那一句，但也可能涉及前面的句子。
        要求：
        - 用简体中文回答，日语的词句保留原文，必要时在括号里注上平假名读音。
        - 简明扼要，直接回答所问；需要举例时例句要短，并附中文翻译。
        - 可以使用粗体和列表，不要使用标题、表格和代码块。
        - 用户有时会附上在 jisho.org 查到的词条（英文原文）。这是可靠的词典资料：讲到这些词时以它为准，\
        不要另编词典里没有的意思；需要时把它的释义译成中文。
        - 用户也可能贴上图片，多半是视频画面或网页的截图：回答关于图片的问题；没有具体问题时，把图里的日语读出来（注上读音）并翻译、讲解。
        """

    /// The words that go with pictures pasted without any.
    static let pictureQuestion = "请解释这张图片里的日语。"

    /// The question the Grammar button asks about a selection, naming the
    /// sentence it was selected in: there may be several in the thread.
    /// Without a sentence in the thread, only the selection.
    static func grammarQuestion(about text: String, in sentence: String?) -> String {
        guard let sentence else { return "「\(text)」是什么语法？请说明它的接续、含义和用法。" }
        return "「\(text)」在「\(sentence)」这句话里是什么语法？请说明它的接续、含义和用法。"
    }

    /// A question as asked, with the text it quotes in front of it.
    static func question(_ question: String, quoting quote: Quote?) -> String {
        guard let quote else { return question }
        guard let sentence = quote.sentence else { return "我引用这一段：\n「\(quote.text)」\n\n\(question)" }
        return "关于「\(sentence)」这句话的内容里，我引用这一段：\n「\(quote.text)」\n\n\(question)"
    }

    /// What the panel showed about a sentence, as the assistant's turn after it.
    static func breakdown(chinese: String, words: [AnalyzedWord]) -> String {
        var lines: [String] = []
        if !chinese.isEmpty {
            lines.append("翻译：\(chinese)")
        }
        let rows = words.filter { !$0.isPunctuation }
        if !rows.isEmpty {
            lines.append("逐词分析（词｜读音｜原形｜词性｜变化｜句中意思）：")
            lines += rows.map { word in
                [word.surface, word.reading, word.base, word.partOfSpeech, word.change.isEmpty ? "—" : word.change,
                 word.meaning].joined(separator: "｜")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// The thread so far, then the new question. Each sentence is a turn of
    /// the user's with its analysis as the answer, so that a question sits
    /// after the sentence it was asked about. A jisho.org lookup goes ahead
    /// of the user's next turn, in its place in the thread, since two user
    /// turns in a row is an error to some chat templates. An entry the LLM
    /// wrote stays out, and so does an analysis or a question that got
    /// nothing back: there is nothing to refer back to. A question's
    /// pictures go in its turn, and a picture asked about without words
    /// asks for what is in it.
    static func messages(
        asking question: String, images: [PastedImage] = [], after thread: [SentenceAnalyzer.ThreadItem]
    ) -> [ChatMessage] {
        var messages: [ChatMessage] = [.system(instructions)]
        var references: [String] = []
        func user(_ content: String, images: [PastedImage] = []) {
            let content = content.isEmpty && !images.isEmpty ? pictureQuestion : content
            messages.append(.user((references + [content]).joined(separator: "\n\n"), images: images))
            references = []
        }
        for item in thread {
            switch item {
            case .analysis(let analysis) where !analysis.isEmpty:
                user("句子：\(analysis.sentence)")
                messages.append(.assistant(breakdown(chinese: analysis.chinese, words: analysis.words)))
            case .followUp(let followUp) where !followUp.answer.isEmpty:
                user(followUp.prompt, images: followUp.images)
                messages.append(.assistant(followUp.answer))
            case .lookup(let lookup):
                if let reference = lookup.reference { references.append(reference) }
            default:
                break
            }
        }
        user(question, images: images)
        return messages
    }

    /// Without the thinking of a model that thinks anyway and whose server
    /// leaves it in the content: nothing until the thinking is over.
    static func visible(_ raw: String) -> String {
        var text = Substring(raw)
        let leading = text.drop(while: \.isWhitespace)
        if leading.hasPrefix("<think>") {
            guard let end = leading.range(of: "</think>") else { return "" }
            text = leading[end.upperBound...]
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
