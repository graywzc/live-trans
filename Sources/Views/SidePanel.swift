import SwiftUI
import WebKit

/// What the right-hand part of the window is showing: Jisho or the
/// sentence analysis, one place to look, one divider, one width. It also
/// holds whether the app is in dev mode, which the header's switch sets and
/// the panel's tabs leave alone.
@MainActor
@Observable
final class SidePanel {
    enum Tab: Hashable {
        case jisho
        case analysis
    }

    /// Open from the first frame: the window is captions and a panel, not
    /// captions that a panel joins once something has been looked up.
    var isPresented = true
    var tab = Tab.jisho

    /// Dev mode: one step of the pipeline run on its own over the whole
    /// video, its captions, its timeline under the captions and the list of
    /// what goes on behind it. Shown as Default, what the app opens in.
    /// Off, the app is in production, shown as Incognito: making captions
    /// and leaving no trace of them. Set by the header's Default | Incognito
    /// switch; Jisho and the analysis work the same in both.
    var isDev = false {
        didSet {
            guard isDev != oldValue else { return }
            store?.set(!isDev, forKey: AppSettings.incognitoMode)
            onDevChange(isDev)
        }
    }
    /// Told when dev mode is entered or left.
    @ObservationIgnored var onDevChange: (Bool) -> Void = { _ in }
    /// Where the mode is kept across launches, once `restoreMode` has run.
    @ObservationIgnored private var store: UserDefaults?

    /// Opens in the mode the app was last in, Default the first time, and
    /// keeps each change of it in `defaults` for the next launch.
    func restoreMode(from defaults: UserDefaults = .standard) {
        isDev = !defaults.bool(forKey: AppSettings.incognitoMode)
        store = defaults
    }

    func show(_ tab: Tab) {
        self.tab = tab
        isPresented = true
    }

    /// `-sidePanel jisho`, `-sidePanel analysis` or `-sidePanel closed`
    /// (UserDefaults reads such arguments) picks what the panel shows at
    /// launch, or leaves the captions alone; `-sidePanel dev` starts in dev
    /// mode. What the panel shows is not persisted: the next ordinary launch
    /// opens it on Jisho again, in the mode last chosen (`restoreMode`).
    func applyLaunchArgument(defaults: UserDefaults = .standard) {
        switch defaults.string(forKey: "sidePanel") {
        case "jisho": show(.jisho)
        case "analysis": show(.analysis)
        case "dev": isDev = true
        case "closed": isPresented = false
        default: break
        }
    }
}

/// Beside the captions rather than over them or in a window that has to be
/// found, so a lookup doesn't mean losing the captions. Each tab keeps what it
/// was showing while the other one is in front, and while the panel is closed.
struct SidePanelView: View {
    static let minWidth: CGFloat = 320

    @Environment(SidePanel.self) private var panel
    @Environment(JishoBrowser.self) private var browser
    @Environment(SentenceAnalyzer.self) private var analyzer

    var body: some View {
        @Bindable var panel = panel
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Picker("Panel", selection: $panel.tab) {
                    Text("Jisho").tag(SidePanel.Tab.jisho)
                    Text("Analysis").tag(SidePanel.Tab.analysis)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                switch panel.tab {
                case .jisho: jishoControls
                case .analysis: analysisControls
                }
                Button {
                    panel.isPresented = false
                } label: {
                    Image(systemName: "xmark")
                }
                .help("Close the panel")
                .keyboardShortcut(.cancelAction)
            }
            .font(.body)
            .buttonStyle(.borderless)
            .padding(.horizontal)
            .padding(.vertical, 10)
            switch panel.tab {
            case .jisho:
                WebView(webView: browser.webView)
                    // Each video has a page of its own (SidePanelBook).
                    .id(ObjectIdentifier(browser))
                    .onAppear(perform: browser.loadHomeIfBlank)
            case .analysis:
                AnalysisView()
                    .id(ObjectIdentifier(analyzer))
            }
        }
    }

    @ViewBuilder
    private var jishoControls: some View {
        Button {
            browser.webView.goBack()
        } label: {
            Image(systemName: "chevron.left")
        }
        .disabled(!browser.canGoBack)
        .help("Back")
        Button {
            browser.webView.goForward()
        } label: {
            Image(systemName: "chevron.right")
        }
        .disabled(!browser.canGoForward)
        .help("Forward")
        Text(browser.title)
            .font(.caption)
            .foregroundStyle(.gray)
            .lineLimit(1)
        Spacer(minLength: 0)
        if browser.isLoading {
            ProgressView()
                .controlSize(.small)
        }
        Button {
            if let url = browser.webView.url {
                NSWorkspace.shared.open(url)
            }
        } label: {
            Image(systemName: "safari")
        }
        .help("Open this page in your browser")
    }

    @ViewBuilder
    private var analysisControls: some View {
        Spacer(minLength: 0)
        if analyzer.isBusy {
            ProgressView()
                .controlSize(.small)
            Button(action: analyzer.cancel) {
                Image(systemName: "stop.fill")
            }
            .help(
                analyzer.analyzing != nil ? "Stop the analysis"
                    : analyzer.isAnswering ? "Stop the answer" : "Stop the lookup"
            )
        }
        Button(action: analyzer.clear) {
            Image(systemName: "trash")
        }
        .disabled(analyzer.thread.isEmpty)
        .help("Clear the analyses, and start the questions over")
    }
}

/// The divider between the captions and the panel; drag it to resize. SwiftUI's
/// HSplitView would do the dragging but opens a pane at its minimum width
/// every time, and its divider position can be neither set nor saved.
struct SplitHandle: NSViewRepresentable {
    static let width: CGFloat = 7

    /// The pointer's x in the window while dragging.
    let onDrag: (CGFloat) -> Void

    func makeNSView(context: Context) -> HandleView {
        HandleView()
    }

    func updateNSView(_ view: HandleView, context: Context) {
        view.onDrag = onDrag
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HandleView, context: Context) -> CGSize? {
        CGSize(width: Self.width, height: proposal.height ?? 0)
    }

    final class HandleView: NSView {
        var onDrag: (CGFloat) -> Void = { _ in }

        // The window is movable by its background; this drag is not that.
        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {}

        override func mouseDragged(with event: NSEvent) {
            onDrag(event.locationInWindow.x)
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.separatorColor.setFill()
            NSRect(x: bounds.midX - 0.5, y: 0, width: 1, height: bounds.height).fill()
        }
    }
}

private struct WebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView {
        webView
    }

    func updateNSView(_ view: WKWebView, context: Context) {}
}
