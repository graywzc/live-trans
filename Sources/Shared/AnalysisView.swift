import SwiftUI

/// The sentences taken apart by the LLM, one after another in one scroll:
/// each with its readings, the Chinese translation, then a row per word, rows
/// appearing as they arrive. In between, in the order they were asked, the
/// questions asked in the field at the bottom, and an entry for each selection
/// that was looked up. Any of the text can be selected and looked up, an
/// entry's own included.
///
/// The Mac's side panel and the phone's sheet: what differs between them,
/// the colours, the Japanese line and the way to Settings, each app gives
/// in its own `Palette`, `AnalysisRuby` and `SettingsButton`.
struct AnalysisView: View {
    static let symbol = "text.magnifyingglass"

    @Environment(SentenceAnalyzer.self) private var analyzer
    @AppStorage(AppSettings.captionFontSize) private var fontSize = 22.0

    @FocusState private var questionIsFocused: Bool

    private var tableFontSize: CGFloat { max(fontSize * 0.7, 13) }

    var body: some View {
        if !analyzer.thread.isEmpty {
            analysis
        } else if ImagePaste.isSupported {
            // A picture can be asked about before any sentence.
            VStack(spacing: 0) {
                empty
                Divider()
                questionField
            }
            .foregroundStyle(Palette.text)
        } else {
            empty
        }
    }

    private var empty: some View {
        ContentUnavailableView(
            "Sentence analysis", systemImage: Self.symbol,
            description: Text(
                ImagePaste.isSupported
                    ? "Point at a caption and click the button at its end to have the sentence explained, or paste a picture below to ask about it."
                    : "Point at a caption and click the button at its end to have the sentence explained."
            )
        )
    }

    private var analysis: some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                ScrollViewReader { scroller in
                    thread(viewportHeight: viewport.size.height)
                        // The sentence, the question or the looked-up text
                        // goes to the top, with what is written about it
                        // growing into the room under it. Also when this
                        // view was not there to see it added: the panel was
                        // closed, or showing Jisho, and a new scroll view
                        // starts at the top, at the first sentence.
                        .onAppear {
                            guard let revealed = analyzer.revealed else { return }
                            scroller.scrollTo(revealed.id, anchor: .top)
                        }
                        .onChange(of: analyzer.revealed) { _, revealed in
                            guard let revealed else { return }
                            withAnimation { scroller.scrollTo(revealed.id, anchor: .top) }
                        }
                }
            }
            Divider()
            questionField
        }
        .foregroundStyle(Palette.text)
    }

    private func thread(viewportHeight: CGFloat) -> some View {
        ScrollView {
            AnalysisThread(fontSize: fontSize, tableFontSize: tableFontSize, lastItemMinHeight: viewportHeight - 45)
        }
    }

    private var questionField: some View {
        @Bindable var analyzer = analyzer
        return VStack(alignment: .leading, spacing: 8) {
            if let quote = analyzer.quote {
                HStack(alignment: .top, spacing: 6) {
                    QuoteView(text: quote.text, fontSize: tableFontSize)
                    Button {
                        analyzer.quote = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.gray)
                    }
                    .buttonStyle(.plain)
                    .help("Remove the quote")
                }
            }
            if !analyzer.draftImages.isEmpty {
                draftImages
            }
            questionRow
        }
        .font(.system(size: tableFontSize))
        .padding(.horizontal)
        .padding(.vertical, 10)
        // Quoting is the start of a question: the field is where it goes.
        .onChange(of: analyzer.quote) { _, quote in
            if quote != nil { questionIsFocused = true }
        }
        .imagePaste(isFocused: questionIsFocused) { images in
            analyzer.draftImages += images
            questionIsFocused = true
        }
    }

    /// The pictures pasted, to go with the question, each with a way out.
    private var draftImages: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(analyzer.draftImages) { image in
                    ImageThumbnail(image: image)
                        .overlay(alignment: .topTrailing) {
                            Button {
                                analyzer.draftImages.removeAll { $0.id == image.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                            .help("Remove the picture")
                            .padding(3)
                        }
                }
            }
        }
        .scrollIndicators(.never)
    }

    private var questionRow: some View {
        @Bindable var analyzer = analyzer
        return HStack(alignment: .bottom, spacing: 8) {
            TextField(
                analyzer.quote != nil ? "Ask about the quote"
                    : ImagePaste.isSupported ? "Ask, or paste a picture" : "Ask about the sentences",
                text: $analyzer.draft, axis: .vertical
            )
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .focused($questionIsFocused)
                .onSubmit(ask)
            Button(action: ask) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: tableFontSize * 1.3))
            }
            .buttonStyle(.plain)
            .foregroundStyle(canSend ? Color.accentColor : .gray)
            .disabled(!canSend)
            .help("Ask (Return)")
        }
    }

    private var canSend: Bool {
        analyzer.canAsk
            && (!analyzer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !analyzer.draftImages.isEmpty)
    }

    /// The question stays in the field if it can't be asked yet.
    private func ask() {
        guard canSend else { return }
        analyzer.ask(analyzer.draft, quoting: analyzer.quote, images: analyzer.draftImages)
        analyzer.draft = ""
        analyzer.quote = nil
        analyzer.draftImages = []
        questionIsFocused = true
    }
}

/// The items of the thread, top to bottom. The scroll view around them is
/// AnalysisView's: apart, they can be drawn to a picture, which a scroll
/// view cannot be.
struct AnalysisThread: View {
    @Environment(SentenceAnalyzer.self) private var analyzer

    let fontSize: CGFloat
    let tableFontSize: CGFloat
    /// Room for the newest item to reach the top of the panel before
    /// anything has been written under it.
    var lastItemMinHeight: CGFloat? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(analyzer.thread.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    // A new sentence starts a new section.
                    if case .analysis = item {
                        Rectangle()
                            .fill(.gray.opacity(0.6))
                            .frame(height: 2)
                            .padding(.vertical, 10)
                    } else {
                        Divider()
                    }
                }
                Group {
                    switch item {
                    case .analysis(let analysis):
                        AnalysisSection(analysis: analysis, fontSize: fontSize, tableFontSize: tableFontSize)
                    case .followUp(let followUp):
                        FollowUpView(
                            followUp: followUp, fontSize: tableFontSize,
                            isLast: followUp.id == analyzer.followUps.last?.id
                        )
                    case .lookup(let lookup):
                        LookupView(
                            lookup: lookup, fontSize: tableFontSize,
                            isLoading: analyzer.lookingUp == lookup.id,
                            onRetry: { analyzer.retryLookup(lookup.id) },
                            onShowInflections: { analyzer.showInflections(of: $0, from: lookup.id) }
                        )
                    }
                }
                // The button a caption's selection gets, but jisho.org's
                // entry comes back here rather than in the Jisho tab, so
                // that later questions go with it: the LLM is told to rely
                // on it rather than on its own idea of the word. Grammar
                // asks about the selection as a question, so it can be asked
                // about further; Quote puts it over the question field, for
                // a question of one's own. All are about the sentence the
                // selection is under.
                .selectionActions(
                    lookUpHelp: { "Look up \($0) on jisho.org, here in the thread" },
                    onLookUp: { analyzer.lookUpOnJisho($0, under: item.id) },
                    canAskGrammar: analyzer.canAsk,
                    onGrammar: { analyzer.askAboutGrammar($0, under: item.id) },
                    onQuote: { analyzer.quote($0, under: item.id) }
                )
                .frame(
                    minHeight: item.id == analyzer.thread.last?.id ? lastItemMinHeight : nil,
                    alignment: .top
                )
                .id(item.id)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }
}

/// One sentence of the thread: its readings, its translation, its words.
private struct AnalysisSection: View {
    @Environment(SentenceAnalyzer.self) private var analyzer

    let analysis: Analysis
    let fontSize: CGFloat
    let tableFontSize: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Readings always: they are the point here, whatever the captions
            // are set to.
            AnalysisRuby(tokens: analysis.ruby, fontSize: fontSize)
            if !analysis.chinese.isEmpty {
                SelectableText(analysis.chinese, size: fontSize * 0.82, color: Palette.orange)
            }
            if !analysis.words.isEmpty {
                table
            }
            switch analysis.phase {
            case .running:
                if analysis.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                }
            case .done:
                EmptyView()
            case .failed(let message):
                VStack(alignment: .leading, spacing: 8) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                    Button("Try Again") { analyzer.retry(analysis.id) }
                }
                .font(.callout)
            case .unconfigured:
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        "Enter the server and model to analyze sentences with under Sentence analysis in Settings.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .foregroundStyle(.orange)
                    HStack {
                        SettingsButton()
                        Button("Try Again") { analyzer.retry(analysis.id) }
                    }
                }
                .font(.callout)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var table: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 8) {
            GridRow {
                Text("词")
                Text("原形")
                Text("变化")
                // Takes the rest of the width, so the table spans the panel
                // from the first row on instead of growing as rows arrive.
                Text("句中意思")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: tableFontSize * 0.85, weight: .semibold))
            .foregroundStyle(.gray)
            ForEach(analysis.words.filter { !$0.isPunctuation }) { word in
                Divider()
                    .gridCellUnsizedAxes(.horizontal)
                GridRow {
                    VStack(alignment: .leading, spacing: 1) {
                        if word.reading != word.surface {
                            SelectableText(word.reading, size: tableFontSize * 0.7, color: Palette.secondary)
                        }
                        SelectableText(word.surface, size: tableFontSize)
                    }
                    .fixedSize()
                    VStack(alignment: .leading, spacing: 1) {
                        SelectableText(word.base, size: tableFontSize)
                        SelectableText(word.partOfSpeech, size: tableFontSize * 0.75, color: Palette.secondary)
                    }
                    .fixedSize()
                    if word.change.isEmpty {
                        Text("—")
                            .foregroundStyle(.secondary)
                    } else {
                        SelectableText(word.change, size: tableFontSize)
                    }
                    SelectableText(word.meaning, size: tableFontSize)
                }
            }
        }
        .font(.system(size: tableFontSize))
    }
}

private struct FollowUpView: View {
    @Environment(SentenceAnalyzer.self) private var analyzer

    let followUp: FollowUp
    let fontSize: CGFloat
    let isLast: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let quote = followUp.quote {
                QuoteView(text: quote.text, fontSize: fontSize)
            }
            if !followUp.images.isEmpty {
                HStack(spacing: 8) {
                    ForEach(followUp.images) { ImageThumbnail(image: $0, height: 72) }
                }
            }
            if !followUp.question.isEmpty {
                SelectableText(followUp.question, size: fontSize, color: Palette.orange)
            }
            if !followUp.answer.isEmpty {
                SelectableText(Self.rendered(followUp.answer), size: fontSize, lineSpacing: 3)
            } else if followUp.error == nil, isLast, analyzer.isAnswering {
                ProgressView()
                    .controlSize(.small)
            }
            if let error = followUp.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.callout)
                if isLast {
                    Button("Try Again", action: analyzer.retryFollowUp)
                        .font(.callout)
                }
            }
        }
        .font(.system(size: fontSize))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Bold, italics and code as such; lists and line breaks as written. An
    /// answer that is still arriving, with its markup half open, reads as text.
    private static func rendered(_ answer: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible
        )
        // Inline-only parsing leaves a list's markers as typed.
        let bulleted = answer.replacing(/(?m)^(\s*)[*-] +/) { "\($0.1)•  " }
        return (try? AttributedString(markdown: bulleted, options: options)) ?? AttributedString(answer)
    }
}

/// Quoted text, as a question shows what it is about: set off by a bar.
private struct QuoteView: View {
    let text: String
    let fontSize: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(.gray.opacity(0.7))
                .frame(width: 3)
            SelectableText(text, size: fontSize * 0.9, color: Palette.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A pasted picture, small; a click shows it larger.
struct ImageThumbnail: View {
    let image: PastedImage
    var height: CGFloat = 56

    @State private var isEnlarged = false

    var body: some View {
        if let picture = Image(pasted: image) {
            let small = size(fitting: CGSize(width: height * 3, height: height))
            picture
                .resizable()
                .frame(width: small.width, height: small.height)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.gray.opacity(0.5)))
                .contentShape(Rectangle())
                .onTapGesture { isEnlarged = true }
                .help("Click to enlarge")
                .popover(isPresented: $isEnlarged) {
                    let large = size(fitting: CGSize(width: 900, height: 650))
                    picture
                        .resizable()
                        .frame(width: large.width, height: large.height)
                        .padding(8)
                }
        }
    }

    /// The picture's shape, no larger than it is nor than `box`.
    private func size(fitting box: CGSize) -> CGSize {
        let width = CGFloat(max(image.width, 1)), height = CGFloat(max(image.height, 1))
        let scale = min(1, box.width / width, box.height / height)
        return CGSize(width: width * scale, height: height * scale)
    }
}
