import SwiftUI
import UniformTypeIdentifiers

/// What the shared analysis views (`AnalysisView`, `LookupView`) take from
/// the Mac: the side panel's colours, white text on its dark background; the
/// Japanese with readings, which can be selected and looked up; and the way
/// to Settings. The phone gives its own in `Sources/iOS/AnalysisPlatform`.
enum Palette {
    static let text: Color = .white
    static let secondary = Color(nsColor: .secondaryLabelColor)
    static let gray = Color(nsColor: .systemGray)
    static let lightGray = Color(nsColor: .lightGray)
    static let orange = Color(nsColor: .systemOrange)
    /// Behind a dictionary entry, to set it off from the explanations.
    static let card = Color.white.opacity(0.07)
}

/// The analyzed sentence with its readings: a FuriganaText, with a
/// selection of its own for the panel's Jisho and Grammar buttons.
struct AnalysisRuby: View {
    let tokens: [RubyToken]
    let fontSize: CGFloat

    /// A range of this sentence.
    @State private var selection: Range<Int>?

    var body: some View {
        FuriganaText(tokens: tokens, fontSize: fontSize, selection: $selection)
    }
}

/// Opens Settings, where the LLM server is entered.
struct SettingsButton: View {
    var body: some View {
        SettingsLink {
            Text("Open Settings")
        }
    }
}

/// Where a word is heard: on what is being listened on, rather than the
/// Mac's default output, which while the Mac's audio is captioned feeds
/// the captions too.
enum PronunciationOutput {
    @MainActor static func deviceUID() -> String? { ClipPlayer.listeningDeviceUID() }
}

extension Image {
    init?(pasted: PastedImage) {
        guard let image = NSImage(data: pasted.jpeg) else { return nil }
        self.init(nsImage: image)
    }
}

/// Pictures pasted into the analysis panel with ⌘V: a screenshot, an image
/// copied from a page, image files copied in Finder.
enum ImagePaste {
    static let isSupported = true
    /// The long side a picture is brought down to: plenty for the text in a
    /// screenshot, and a request a few hundred kB per picture.
    static let maxSide = 1600

    /// What there is to paste as pictures; nothing when the pasteboard has
    /// text, which the field pastes as it always has. An image file copied in
    /// Finder also comes with its name as text, and is the file.
    static func images(from pasteboard: NSPasteboard) -> [PastedImage] {
        let files = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [
                .urlReadingFileURLsOnly: true,
                .urlReadingContentsConformToTypes: [UTType.image.identifier],
            ]
        ) as? [URL] ?? []
        if !files.isEmpty {
            return files.compactMap { NSImage(contentsOf: $0) }.compactMap(pasted)
        }
        let hasText = pasteboard.pasteboardItems?.contains { $0.string(forType: .string) != nil } ?? false
        guard !hasText,
              let images = pasteboard.readObjects(forClasses: [NSImage.self]) as? [NSImage]
        else { return [] }
        return images.compactMap(pasted)
    }

    /// At most `maxSide` on its long side, on white where it was transparent.
    static func pasted(_ image: NSImage) -> PastedImage? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              source.width > 0, source.height > 0
        else { return nil }
        let scale = min(1, Double(maxSide) / Double(max(source.width, source.height)))
        let width = max(1, Int((Double(source.width) * scale).rounded()))
        let height = max(1, Int((Double(source.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage(),
              let jpeg = NSBitmapImageRep(cgImage: scaled).representation(
                  using: .jpeg, properties: [.compressionFactor: 0.85]
              )
        else { return nil }
        return PastedImage(jpeg: jpeg, width: width, height: height)
    }
}

extension View {
    /// ⌘V with pictures on the pasteboard adds them, while the question
    /// field is focused or no text anywhere in the window is: the panel is
    /// in the main window, and a picture has nowhere else to go. Text is
    /// left to whatever has the focus.
    func imagePaste(isFocused: Bool, onPaste: @escaping ([PastedImage]) -> Void) -> some View {
        background(PasteCatcher(isFocused: isFocused, onPaste: onPaste))
    }
}

/// The field is SwiftUI's, whose editor pastes text only and beeps at a
/// picture, so the keystroke is caught before it gets there.
private struct PasteCatcher: NSViewRepresentable {
    let isFocused: Bool
    let onPaste: ([PastedImage]) -> Void

    func makeNSView(context: Context) -> ImagePasteCatcher { ImagePasteCatcher() }

    func updateNSView(_ view: ImagePasteCatcher, context: Context) {
        view.isFocused = isFocused
        view.onPaste = onPaste
    }

    static func dismantleNSView(_ view: ImagePasteCatcher, coordinator: ()) {
        view.stop()
    }
}

/// Watches the window's keystrokes for ⌘V while it is in one.
final class ImagePasteCatcher: NSView {
    var isFocused = false
    /// The tests' own instead of the user's clipboard.
    var pasteboard = NSPasteboard.general
    var onPaste: ([PastedImage]) -> Void = { _ in }
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.pastes(event) else { return event }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func pastes(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        guard let window, event.window === window, modifiers == .command,
              event.charactersIgnoringModifiers == "v",
              isFocused || !(window.firstResponder is NSText)
        else { return false }
        let images = ImagePaste.images(from: pasteboard)
        guard !images.isEmpty else { return false }
        onPaste(images)
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
