import SwiftUI

/// A looked-up selection, set out the way jisho.org sets out a word: the
/// headword under its reading, tags, numbered meanings under their part of
/// speech, then the grammar. All of it can be selected and looked up in turn.
/// An entry from jisho.org says so, and is in jisho.org's English; a verb or
/// adjective in one offers jisho.org's inflection table, which is shown as
/// a lookup of its own. The word of any entry can be heard.
/// Shared by the Mac's panel and the phone's sheet, through each app's
/// `Palette` and `SelectableText`.
struct LookupView: View {
    static let symbol = "character.book.closed"

    let lookup: Lookup
    let fontSize: CGFloat
    /// The entry is still being written.
    let isLoading: Bool
    var onRetry: (() -> Void)?
    /// Show inflections was clicked under the entry.
    var onShowInflections: ((DictionaryEntry) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: Self.symbol)
                SelectableText(lookup.text, size: fontSize * 0.85, weight: .semibold, color: Palette.gray)
                if lookup.source == .jisho {
                    Text("jisho.org")
                }
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .font(.system(size: fontSize * 0.85))
            .foregroundStyle(.gray)
            ForEach(lookup.entries) { entry in
                EntryView(
                    entry: entry, fontSize: fontSize, isFromJisho: lookup.source == .jisho,
                    onShowInflections: lookup.source == .jisho ? onShowInflections : nil
                )
            }
            if let table = lookup.inflections {
                InflectionTableView(table: table, fontSize: fontSize)
            }
            if !lookup.grammar.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("语法")
                        .font(.system(size: fontSize * 0.85, weight: .semibold))
                        .foregroundStyle(.gray)
                    ForEach(lookup.grammar) { point in
                        VStack(alignment: .leading, spacing: 2) {
                            SelectableText(point.form, size: fontSize, weight: .semibold)
                            if !point.explanation.isEmpty {
                                SelectableText(point.explanation, size: fontSize, color: Palette.lightGray)
                            }
                        }
                    }
                }
            }
            if lookup.source == .jisho, lookup.isEmpty, lookup.error == nil, !isLoading {
                Text("jisho.org has no entry for this.")
                    .foregroundStyle(.gray)
                    .font(.callout)
            }
            if let error = lookup.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .textSelection(.enabled)
                if let onRetry {
                    Button("Try Again", action: onRetry)
                        .font(.callout)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct EntryView: View {
    let entry: DictionaryEntry
    let fontSize: CGFloat
    /// jisho.org's entry came with its recording, if jisho.org has one;
    /// for one the LLM wrote, jisho.org is asked when the word is played.
    var isFromJisho = false
    var onShowInflections: ((DictionaryEntry) -> Void)?

    private var pronouncer: Pronouncer { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    if !entry.reading.isEmpty, entry.reading != entry.headword {
                        SelectableText(entry.reading, size: fontSize * 0.8, color: Palette.lightGray)
                    }
                    SelectableText(entry.headword, size: fontSize * 1.7)
                }
                if !entry.headword.isEmpty {
                    Button {
                        pronouncer.play(entry, findingRecording: !isFromJisho)
                    } label: {
                        Image(systemName: pronouncer.isPlaying(entry) ? "speaker.wave.2.fill" : "speaker.wave.2")
                            .font(.system(size: fontSize * 0.9))
                            .foregroundStyle(pronouncer.isPlaying(entry) ? Palette.orange : Palette.lightGray)
                            .frame(width: fontSize * 1.6, height: fontSize * 1.5)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // Level with the headword rather than under its descenders.
                    .padding(.bottom, fontSize * 0.3)
                    .help(entry.audio != nil
                        ? "Hear jisho.org's recording of \(entry.headword)"
                        : isFromJisho
                        ? "Hear \(entry.headword) in the system's Japanese voice: jisho.org has no recording of it"
                        : "Hear \(entry.headword): jisho.org's recording if it has one, or the system's Japanese voice")
                    .accessibilityLabel("Play \(entry.headword)")
                }
            }
            if !entry.tags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(entry.tags, id: \.self) { tag in
                        Text(tag)
                            .font(.system(size: fontSize * 0.7, weight: .medium))
                            // The tag's own colours, whatever the page's.
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Self.color(ofTag: tag), in: RoundedRectangle(cornerRadius: 3))
                    }
                }
            }
            // Where jisho.org has it: under the tags, for the words it
            // has a table for.
            if let onShowInflections, InflectionTable(entry: entry) != nil {
                Button {
                    onShowInflections(entry)
                } label: {
                    Text("Show inflections")
                        .font(.system(size: fontSize * 0.8))
                        .underline()
                        .foregroundStyle(Color(red: 0.4, green: 0.6, blue: 0.95))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("jisho.org's table of the forms of \(entry.headword), here in the thread")
            }
            ForEach(Array(entry.senses.enumerated()), id: \.element.id) { index, sense in
                // As on jisho.org, the part of speech heads the meanings
                // that share it rather than being repeated on each.
                if !sense.partOfSpeech.isEmpty,
                   index == 0 || entry.senses[index - 1].partOfSpeech != sense.partOfSpeech {
                    SelectableText(sense.partOfSpeech, size: fontSize * 0.8, color: Palette.gray)
                        .padding(.top, 2)
                }
                SenseView(sense: sense, number: index + 1, fontSize: fontSize)
            }
        }
    }

    /// jisho.org's green for a common word; grey for the rest.
    private static func color(ofTag tag: String) -> Color {
        tag.contains("常用") || tag == Jisho.commonTag ? Color(red: 0.35, green: 0.6, blue: 0.2) : Color(white: 0.35)
    }
}

private struct SenseView: View {
    let sense: Sense
    let number: Int
    let fontSize: CGFloat

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text("\(number).")
                .font(.system(size: fontSize).monospacedDigit())
                .foregroundStyle(.gray)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .top, spacing: 8) {
                    SelectableText(sense.definition, size: fontSize)
                    if sense.appliesHere {
                        Text("本句")
                            .font(.system(size: fontSize * 0.7, weight: .medium))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.orange, in: RoundedRectangle(cornerRadius: 3))
                            .help("The meaning in this sentence")
                    }
                }
                if !sense.note.isEmpty {
                    SelectableText(sense.note, size: fontSize * 0.85, color: Palette.lightGray)
                }
                if !sense.example.isEmpty {
                    SelectableText(sense.example, size: fontSize * 0.9, color: Palette.lightGray)
                        .padding(.top, 2)
                    if !sense.exampleChinese.isEmpty {
                        SelectableText(sense.exampleChinese, size: fontSize * 0.85, color: Palette.gray)
                    }
                }
            }
        }
    }
}

/// jisho.org's inflection table: a row per form, affirmative and negative,
/// under the part of speech it is for. Each form can be selected.
private struct InflectionTableView: View {
    let table: InflectionTable
    let fontSize: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SelectableText(table.caption, size: fontSize * 0.8, color: Palette.gray)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    Text("Affirmative")
                    Text("Negative")
                }
                .font(.system(size: fontSize * 0.75, weight: .semibold))
                .foregroundStyle(.gray)
                ForEach(table.rows, id: \.label) { row in
                    GridRow(alignment: .lastTextBaseline) {
                        Text(row.label)
                            .font(.system(size: fontSize * 0.75, weight: .semibold))
                            .foregroundStyle(.gray)
                        FormView(form: row.affirmative, fontSize: fontSize)
                        FormView(form: row.negative, fontSize: fontSize)
                    }
                }
            }
        }
    }
}

private struct FormView: View {
    let form: InflectionTable.Form
    let fontSize: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The reading of 来, which changes with the form.
            if let furigana = form.furigana {
                Text(furigana)
                    .font(.system(size: fontSize * 0.55))
                    .foregroundStyle(Palette.lightGray)
            }
            // A form is never broken over lines; the labels give way.
            SelectableText(form.text, size: fontSize * 0.9)
                .fixedSize()
        }
    }
}
